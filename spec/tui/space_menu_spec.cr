require "../spec_helper"
require "../support/memory_backend"
require "../support/fake_context"

include Gori::Tui

# The rows of the Sub-tabs… card (#1274 Decision 8): a pane view of a tab with a strip draws
# the SUB-TABS bucket as that one row on `T`, and descending shows the bucket. Leaves `menu`
# back at level 1.
private def subtabs_card_ids(menu : Gori::Tui::SpaceMenu) : Array(String)
  entry = menu.entry_for(Gori::Verb::Registry::SUBTABS_FOLD.key)
  return [] of String unless entry && entry.family?
  menu.activate(entry)
  ids = menu.entries.map(&.id)
  menu.back
  ids
end

describe Gori::Tui::SpaceMenu do
  it "lists ONLY the focused area's own verbs that carry a menu key" do
    ctx = FakeExecContext.new
    ctx.selected = 5_i64 # flow-gated Body actions available
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Body, :common, ctx)

    menu.entries.size.should be > 0
    menu.entries.all?(&.scope.body?).should be_true           # strictly scope-local
    menu.entries.all?(&.menu_key).should be_true              # every shown entry has a key
    menu.entries.map(&.id).should contain("history.repeater") # an area action
    menu.entries.map(&.id).should_not contain("app.quit")     # NOT the app-control (palette) surface
  end

  it "resolves a mnemonic key to its verb (and nil for an unmapped key)" do
    ctx = FakeExecContext.new
    ctx.selected = 5_i64
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Body, :common, ctx)

    menu.entry_for('y').try(&.verb).try(&.id).should eq("history.copy")
    menu.entry_for('Y').try(&.verb).try(&.id).should eq("history.copy-as") # pairs with 'y' (was 'F')
    menu.entry_for('r').try(&.verb).try(&.id).should eq("history.repeater")
    # `d` deletes the row (its bare key, now that Discover sits in Send flow to…) and `X`
    # wipes the tab.
    menu.entry_for('d').try(&.verb).try(&.id).should eq("history.delete")
    menu.entry_for('>').try(&.id).should eq("family:send_flow")
    menu.entry_for('X').try(&.verb).try(&.id).should eq("history.clear")
    # The column editor is a Display… row (#1274), so `C` and `V` are free again.
    menu.entry_for('Z').try(&.id).should eq("family:display")
    menu.entry_for('C').try(&.verb).should be_nil
    menu.entry_for('V').try(&.verb).should be_nil
    menu.entry_for('Q').try(&.verb).should be_nil # no entry bound to this key
  end

  it "replaces a menu that no longer fits with a close hint" do
    ctx = FakeExecContext.new
    ctx.selected = 5_i64
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Body, :common, ctx)
    area = Layout.compute(40, 8).body
    backend = MemoryBackend.new(40, 8)

    menu.render(Screen.new(backend), area)
    menu.box(area).empty?.should be_true
    backend.contains?("menu too small · esc to close").should be_true
    menu.row_at(area, area.x + 2, area.y + 1).should be_nil
  end

  # The regression: project.copy ('Y') and project.select-line ('x') sat in Verb::Scope::Body
  # gated only on project_desc_read_mode?, which is tab-blind and true from boot (ProjectView's
  # pane defaults to :desc). Both rendered in the History list's menu, where their handlers'
  # :history branch does nothing outside the detail drill-in — two entries that copied nothing
  # and selected nothing. The scope split plus the current_tab check keeps them out.
  it "never shows the Project description pane's verbs in the History list menu" do
    ctx = FakeExecContext.new
    ctx.selected = 5_i64
    ctx.project_desc_read_mode = true # ProjectView's boot default, whatever tab is up
    ctx.selection_active = true       # …and a live selection, so the 'v'/'S' pair would qualify too
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Body, :common, ctx)

    ids = menu.entries.map(&.id)
    %w[project.copy project.select-line project.clear-selection project.send-to].each do |id|
      ids.should_not contain(id)
    end
  end

  # The Env pane offers `a`/`e`/`d`/`y` (the prefix is palette-only since #1282), and NOTHING on `s` — the token
  # grammar used to live there, and it is now `gori settings env-syntax`'s alone (it has to
  # re-spell the tokens already stored in the project, which a setting-write cannot do). `s` in
  # this tab belongs to the Activity pane's source filter, in its own scope.
  it "claims no `s` in the Env scope, and keeps Activity's out of it" do
    ctx = FakeExecContext.new
    ctx.current_tab = :project
    registry = Gori::Verbs.registry

    env_menu = SpaceMenu.new(registry)
    env_menu.open(Gori::Verb::Scope::Env, :common, ctx)
    env_menu.entry_for('s').try(&.verb).should be_nil
    env_menu.entries.map(&.id).should contain("env.add-var")

    activity = SpaceMenu.new(registry)
    activity.open(Gori::Verb::Scope::ProjectActivity, :common, ctx)
    activity.entries.map(&.id).should_not contain("env.edit-prefix")
  end

  it "lists the Project description pane's own verbs under its own scope" do
    ctx = FakeExecContext.new
    ctx.current_tab = :project
    ctx.project_desc_read_mode = true
    ctx.selection_active = true
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::ProjectDesc, :common, ctx)

    menu.entries.all?(&.scope.project_desc?).should be_true
    menu.entry_for('y').try(&.verb).try(&.id).should eq("project.copy") # the key the pane raw-dispatches
    menu.entry_for('x').try(&.verb).try(&.id).should eq("project.select-line")
    menu.entry_for('S').try(&.verb).try(&.id).should eq("project.send-to")
  end

  it "moves the selection within entries (clamped both ends)" do
    ctx = FakeExecContext.new
    ctx.selected = 5_i64
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Body, :common, ctx)

    menu.move(-5)
    menu.selected.should eq(0)
    menu.move(99)
    menu.selected.should eq(menu.entries.size - 1)
  end

  it "lists the open flow's actions in the History detail scope (mirrors the list menu)" do
    ctx = FakeExecContext.new
    ctx.selected = 5_i64
    ctx.detail_navigable = true # so detail.select-line ('x') is available in the menu
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::HistoryDetail, :common, ctx) # detail drill-in is navigable now

    menu.entries.size.should be > 0
    menu.entries.all?(&.scope.history_detail?).should be_true # strictly scope-local
    ids = menu.entries.map(&.id)
    ids.should contain("detail.repeater") # flow action carried over from the list
    ids.should contain("family:display")  # the view toggles, one level down
    ids.should contain("detail.delete")   # destructive parity with the list menu
    ids.should_not contain("detail.toggle-hex")
    menu.entry_for('r').try(&.verb).try(&.id).should eq("detail.repeater")
    menu.entry_for('x').try(&.verb).try(&.id).should eq("detail.select-line")
    menu.entry_for('e').try(&.verb).should be_nil
    # 'd' here too, so the drill-in does not read `X` as "this one" while the list one
    # keystroke away reads it as "all of them".
    menu.entry_for('d').try(&.verb).try(&.id).should eq("detail.delete")
    menu.activate(menu.entry_for('Z')).should be_nil
    menu.entry_for('x').try(&.verb).try(&.id).should eq("detail.toggle-hex")
  end

  it "lists the scope-rule actions in the Project scope pane (space replaced the lens toggle)" do
    ctx = FakeExecContext.new
    ctx.scope_has_rule = true # edit/delete are gated on a selected rule
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Project, :common, ctx)

    ids = menu.entries.map(&.id)
    ids.should contain("scope.lens-toggle") # the lens toggle is now a menu item, not a bare space key
    ids.should contain("scope.add-rule")
    ids.should contain("scope.edit-rule")
    ids.should contain("scope.delete-rule")
    menu.entry_for('s').try(&.verb).try(&.id).should eq("scope.lens-toggle")
    menu.entry_for('a').try(&.verb).try(&.id).should eq("scope.add-rule")
  end

  it "lists env-var actions (not scope rules) in the Project ENV pane, and leaves change-prefix to the palette" do
    ctx = FakeExecContext.new
    ctx.env_has_var = true # edit/delete are gated on a selected var
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Env, :common, ctx)

    menu.entries.all?(&.scope.env?).should be_true # strictly scope-local — no scope-rule bleed
    menu.entries.all?(&.menu_key).should be_true
    ids = menu.entries.map(&.id)
    ids.should contain("env.add-var")
    ids.should contain("env.edit-var")
    ids.should contain("env.delete-var")
    ids.should_not contain("env.edit-prefix") # palette-only (#1282)
    ids.should_not contain("scope.add-rule")  # the old, wrong menu is gone
    menu.entry_for('a').try(&.verb).try(&.id).should eq("env.add-var")
    menu.entry_for('p').try(&.verb).should be_nil
  end

  it "hides the env-var edit/delete entries when no var is selected" do
    ctx = FakeExecContext.new # env_has_var defaults to false
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Env, :common, ctx)

    ids = menu.entries.map(&.id)
    ids.should contain("env.add-var") # always available
    ids.should_not contain("env.edit-var")
    ids.should_not contain("env.delete-var")
  end

  it "lists the Notes tab's actions in the Notes scope (reachable from the sub-tab strip)" do
    ctx = FakeExecContext.new
    ctx.current_tab = :notes
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Notes, :common, ctx, subtabs: true)

    menu.entries.size.should be > 0
    menu.entries.all?(&.scope.notes?).should be_true
    menu.entries.all?(&.menu_key).should be_true
    ids = menu.entries.map(&.id)
    ids.should contain("notes.copy")
    ids.should contain("notes.select-line")
    menu.entry_for('y').try(&.verb).try(&.id).should eq("notes.copy")
    menu.entry_for('x').try(&.verb).try(&.id).should eq("notes.select-line")
    # The note body folds the strip's rows into Sub-tabs… (#1274): `T n`, `T w`.
    ids.should contain("family:subtabs")
    menu.entry_for('n').try(&.verb).should be_nil
    card = subtabs_card_ids(menu)
    card.should contain("notes.new")
    card.should contain("notes.close")
  end

  it "lists the Probe list's detail-parity actions (promote, evidence, delete)" do
    ctx = FakeExecContext.new
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Probe, :common, ctx)

    ids = menu.entries.map(&.id)
    ids.should contain("probe.promote-selected")
    ids.should contain("probe.open-evidence")
    ids.should contain("probe.repeater-evidence")
    ids.should contain("probe.delete-selected")
    menu.entry_for('p').try(&.verb).try(&.id).should eq("probe.promote-selected")
    menu.entry_for('o').try(&.verb).try(&.id).should eq("probe.open-evidence")
    menu.entry_for('r').try(&.verb).try(&.id).should eq("probe.repeater-evidence")
    menu.entry_for('d').try(&.verb).try(&.id).should eq("probe.delete-selected")
    menu.entry_for('v').try(&.verb).try(&.id).should eq("probe.open")
    menu.entry_for('G').try(&.verb).try(&.id).should eq("probe.dismiss-code")
  end

  it "lists the Decoder tab's actions in the Decoder scope (reachable from the sub-tab strip)" do
    ctx = FakeExecContext.new
    ctx.current_tab = :decoder   # the Decoder verbs gate on the active tab
    ctx.decoder_read_mode = true # so COMMON's Copy is available too
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Decoder, :common, ctx)

    menu.entries.size.should be > 0
    menu.entries.all?(&.scope.decoder?).should be_true # strictly scope-local
    menu.entries.all?(&.menu_key).should be_true       # every shown entry has a key
    ids = menu.entries.map(&.id)
    ids.should contain("decoder.copy") # the single smart Copy (copy-all is gone)
    menu.entry_for('y').try(&.verb).try(&.id).should eq("decoder.copy")
  end

  it "shows Decoder's New/Close from every context — tab bar, strip and each body pane" do
    ctx = FakeExecContext.new
    ctx.current_tab = :decoder
    ctx.decoder_read_mode = true    # so COMMON's Copy shows too, for a fuller COMMON+CONTEXT picture
    ctx.subtab_search_tab_count = 2 # …and the strip's search/filter rows
    menu = SpaceMenu.new(Gori::Verbs.registry)

    # Tab-bar focus (@focus == :menu): COMMON + the TAB group (find/filter sub-tabs).
    # Save/Load are palette-only (#1282) — `^S`/`^O`, found by name from every view; see
    # the :chain example below.
    menu.open(Gori::Verb::Scope::Decoder, :tab, ctx, subtabs: true)
    ids = menu.entries.map(&.id)
    ids.should contain("decoder.copy")
    ids.should contain("decoder.new")
    ids.should contain("decoder.close")
    ids.should_not contain("decoder.save")
    menu.entry_for('n').try(&.verb).try(&.id).should eq("decoder.new")
    menu.entry_for('w').try(&.verb).try(&.id).should eq("decoder.close")

    # Sub-tab strip focus (@focus == :subtabs): Decoder now has its OWN :subtab verbs
    # (rename + duplicate, mirroring Repeater/Fuzzer) — COMMON + SUBTAB, New/Close/Copy/
    # Rename/Duplicate all reachable from the strip.
    menu.open(Gori::Verb::Scope::Decoder, :subtab, ctx, subtabs: true)
    ids = menu.entries.map(&.id)
    ids.should contain("decoder.copy")
    ids.should contain("decoder.new")
    ids.should contain("decoder.close")
    ids.should contain("decoder.rename-subtab")
    ids.should contain("decoder.duplicate-subtab")
    menu.entry_for('e').try(&.verb).try(&.id).should eq("decoder.rename-subtab")
    menu.entry_for('d').try(&.verb).try(&.id).should eq("decoder.duplicate-subtab")
    ids.should contain("decoder.find-subtab") # :tab rides in the SAME bucket now (#1055)

    # Body-pane focus: New/Close are still reachable INSIDE the body panes (Round 4), now
    # one level down in Sub-tabs… (#1274 Decision 8). Cycle output mode is `^X`, palette-only.
    menu.open(Gori::Verb::Scope::Decoder, :output, ctx, subtabs: true)
    ids = menu.entries.map(&.id)
    ids.should_not contain("decoder.mode")
    ids.should_not contain("decoder.new")
    card = subtabs_card_ids(menu)
    card.should contain("decoder.new")
    card.should contain("decoder.close")
    card.should contain("decoder.find-subtab") # the whole SUB-TABS bucket, :tab included

    # CHAIN pane: CHAIN has no actions of its own, so this is COMMON plus Sub-tabs….
    menu.open(Gori::Verb::Scope::Decoder, :chain, ctx, subtabs: true)
    ids = menu.entries.map(&.id)
    ids.should contain("family:subtabs")
    ids.should_not contain("decoder.mode")
    subtabs_card_ids(menu).should contain("decoder.close")
  end

  it "yields COMMON + the focus-area's own group when opened with a non-common section (Repeater), and a single flat group for :common" do
    ctx = FakeExecContext.new
    ctx.current_tab = :repeater
    menu = SpaceMenu.new(Gori::Verbs.registry)

    menu.open(Gori::Verb::Scope::Repeater, :request, ctx)
    ids = menu.entries.map(&.id)
    ids.should contain("repeater.send")           # COMMON
    ids.should contain("repeater.insert-marker")  # :request
    ids.should_not contain("repeater.toggle-sni") # a DIFFERENT section (:target) — no bleed
    menu.entry_for('I').try(&.verb).try(&.id).should eq("repeater.insert-marker")

    backend = MemoryBackend.new(100, 30)
    menu.render(Screen.new(backend), Rect.new(0, 0, 100, 28))
    backend.contains?("SPACE · REQUEST").should be_true # card title carries the section label
    backend.contains?("COMMON").should be_true          # dim group header
    backend.contains?("REQUEST").should be_true

    # :common alone → single flat group: no header, no :request bleed.
    menu.open(Gori::Verb::Scope::Repeater, :common, ctx)
    ids = menu.entries.map(&.id)
    ids.should contain("repeater.send")
    ids.should_not contain("repeater.insert-marker")

    backend2 = MemoryBackend.new(100, 30)
    menu.render(Screen.new(backend2), Rect.new(0, 0, 100, 28))
    backend2.contains?("SPACE · COMMON").should be_false # flat render — no section suffix
  end

  # #442 — History's Body menu has no context SECTION, so the card title is normally a
  # bare "SPACE". A banner has to reach that branch too, or a batch action over 3 marked
  # flows would look identical to a single-flow one. It is also the branch that carries
  # SEMANTIC groups, which must not leak a focus-area label into the title.
  it "puts a state banner in the card title, and never a focus-area label on a semantically-grouped menu" do
    ctx = FakeExecContext.new
    ctx.selected = 5_i64
    menu = SpaceMenu.new(Gori::Verbs.registry)

    menu.open(Gori::Verb::Scope::Body, :common, ctx, banner: "3 MARKED")
    backend = MemoryBackend.new(100, 30)
    menu.render(Screen.new(backend), Rect.new(0, 0, 100, 28))
    backend.contains?("SPACE · 3 MARKED").should be_true
    # Semantic bands render (VIEW/SEND/…), but the focus-area label never does: there is
    # no focused sub-area here, so "COMMON" would be naming something that isn't shown.
    backend.contains?("─ VIEW ─").should be_true
    backend.contains?("COMMON").should be_false

    # No banner ⇒ byte-identical to before (a bare "SPACE" card).
    menu.open(Gori::Verb::Scope::Body, :common, ctx)
    backend2 = MemoryBackend.new(100, 30)
    menu.render(Screen.new(backend2), Rect.new(0, 0, 100, 28))
    backend2.contains?("SPACE").should be_true
    backend2.contains?("SPACE ·").should be_false
  end

  # The Issues list gets the same batch surface: marking is what makes the EXISTING menu
  # plural, so the mark verbs and the two list pickers have to front it on their own keys.
  it "fronts the Issues list's mark + batch entries, with Clear marks appearing only over a set" do
    ctx = FakeExecContext.new
    ctx.current_tab = :issues
    ctx.selected_issue = 3_i64
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Issues, :common, ctx)

    menu.entries.all?(&.scope.issues?).should be_true
    menu.entry_for('t').try(&.verb).try(&.id).should eq("issues.mark-toggle")
    menu.entry_for('T').try(&.verb).try(&.id).should eq("issues.mark-all")
    menu.entry_for('s').try(&.verb).try(&.id).should eq("issues.set-severity")
    menu.entry_for('C').try(&.verb).try(&.id).should eq("issues.set-status")
    menu.entry_for('d').try(&.verb).try(&.id).should eq("issues.delete")
    menu.entry_for('N').try(&.verb).should be_nil # nothing marked yet

    ctx.issue_marks = [3_i64, 8_i64]
    menu.open(Gori::Verb::Scope::Issues, :common, ctx, banner: "2 MARKED")
    menu.entry_for('N').try(&.verb).try(&.id).should eq("issues.mark-clear")
    backend = MemoryBackend.new(100, 30)
    menu.render(Screen.new(backend), Rect.new(0, 0, 100, 28))
    backend.contains?("SPACE · 2 MARKED").should be_true
  end

  it "yields COMMON + the focus-area's own group when opened with a non-common section (Fuzzer)" do
    ctx = FakeExecContext.new
    ctx.current_tab = :fuzzer
    menu = SpaceMenu.new(Gori::Verbs.registry)

    menu.open(Gori::Verb::Scope::Fuzzer, :template, ctx, subtabs: true)
    ids = menu.entries.map(&.id)
    ids.should contain("fuzz.run")       # COMMON
    ids.should contain("family:subtabs") # SUB-TABS — folded into one row in every pane
    ids.should contain("fuzz.automark")  # :template
    subtabs_card_ids(menu).should contain("fuzz.new")
    # 'a', matching `repeater.auto-mark`. It was 'm' here while the Repeater — the pane most
    # operators learn first — has always used 'a' for the same action.
    menu.entry_for('a').try(&.verb).try(&.id).should eq("fuzz.automark")

    # From the tab bar the card is COMMON ∪ SUB-TABS — same bucket, one fewer.
    menu.open(Gori::Verb::Scope::Fuzzer, :tab, ctx, subtabs: true)
    ids = menu.entries.map(&.id)
    ids.should contain("fuzz.run")
    ids.should contain("fuzz.new")
    ids.should_not contain("fuzz.automark") # :template-only — no bleed
    menu.entry_for('n').try(&.verb).try(&.id).should eq("fuzz.new")
  end

  it "populates Repeater's :subtab group with rename/close/duplicate (Round 4 — was raw key-dispatch)" do
    ctx = FakeExecContext.new
    ctx.current_tab = :repeater
    ctx.repeater_tab_count = 1 # gate duplicate availability
    menu = SpaceMenu.new(Gori::Verbs.registry)

    menu.open(Gori::Verb::Scope::Repeater, :subtab, ctx, subtabs: true)
    ids = menu.entries.map(&.id)
    ids.should contain("repeater.send")              # COMMON
    ids.should contain("repeater.rename-subtab")     # :subtab
    ids.should contain("repeater.close-subtab")      # :subtab
    ids.should contain("repeater.duplicate-subtab")  # :subtab
    ids.should_not contain("repeater.insert-marker") # a DIFFERENT section (:request) — no bleed
    menu.entry_for('e').try(&.verb).try(&.id).should eq("repeater.rename-subtab")
    menu.entry_for('w').try(&.verb).try(&.id).should eq("repeater.close-subtab")
    menu.entry_for('d').try(&.verb).try(&.id).should eq("repeater.duplicate-subtab")
  end

  it "populates Repeater's :response Display… card with diff/hex alongside pretty (Round 4 — was raw key-dispatch)" do
    ctx = FakeExecContext.new
    ctx.current_tab = :repeater
    ctx.repeater_read_mode = true # so repeater.select-line ('x') is available in the menu
    ctx.repeater_tab_count = 1    # …and the strip's Duplicate, inside Sub-tabs…
    menu = SpaceMenu.new(Gori::Verbs.registry)

    menu.open(Gori::Verb::Scope::Repeater, :response, ctx, subtabs: true)
    ids = menu.entries.map(&.id)
    ids.should contain("repeater.send")  # COMMON
    ids.should contain("family:display") # the :response toggles, one level down
    # `x` is select-line; the toggles keep their own letters inside Display… (#1274), where
    # nothing competes, and the strip's Duplicate is `T d` in Sub-tabs….
    menu.entry_for('d').try(&.verb).should be_nil
    menu.entry_for('D').try(&.verb).should be_nil
    subtabs_card_ids(menu).should contain("repeater.duplicate-subtab")
    menu.entry_for('x').try(&.verb).try(&.id).should eq("repeater.select-line")
    menu.activate(menu.entry_for('Z')).should be_nil
    menu.entries.map(&.id).should eq(%w[repeater.toggle-resp-hex repeater.toggle-pretty repeater.toggle-unicode repeater.toggle-diff repeater.toggle-reflected])
    menu.entry_for('p').try(&.verb).try(&.id).should eq("repeater.toggle-pretty")
    menu.entry_for('d').try(&.verb).try(&.id).should eq("repeater.toggle-diff")
    menu.entry_for('x').try(&.verb).try(&.id).should eq("repeater.toggle-resp-hex")
  end

  it "populates Fuzzer's :subtab group with rename/close/duplicate (Round 4 — was raw key-dispatch)" do
    ctx = FakeExecContext.new
    ctx.current_tab = :fuzzer
    menu = SpaceMenu.new(Gori::Verbs.registry)

    menu.open(Gori::Verb::Scope::Fuzzer, :subtab, ctx, subtabs: true)
    ids = menu.entries.map(&.id)
    ids.should contain("fuzz.run")              # COMMON
    ids.should contain("fuzz.rename-subtab")    # :subtab
    ids.should contain("fuzz.close-subtab")     # :subtab
    ids.should contain("fuzz.duplicate-subtab") # :subtab
    ids.should_not contain("fuzz.automark")     # a body pane's section — never bleeds into the strip's card
    menu.entry_for('e').try(&.verb).try(&.id).should eq("fuzz.rename-subtab")
    menu.entry_for('w').try(&.verb).try(&.id).should eq("fuzz.close-subtab")
    menu.entry_for('d').try(&.verb).try(&.id).should eq("fuzz.duplicate-subtab")
  end

  it "populates Decoder's :subtab group with rename/duplicate (asymmetry fix — was flat COMMON, no way to rename from the strip)" do
    ctx = FakeExecContext.new
    ctx.current_tab = :decoder
    ctx.subtab_search_tab_count = 2 # so the strip's search + filter rows are available
    menu = SpaceMenu.new(Gori::Verbs.registry)

    menu.open(Gori::Verb::Scope::Decoder, :subtab, ctx, subtabs: true)
    ids = menu.entries.map(&.id)
    ids.should contain("decoder.new")              # SUB-TABS
    ids.should contain("decoder.rename-subtab")    # SUB-TABS
    ids.should contain("decoder.duplicate-subtab") # SUB-TABS
    ids.should_not contain("decoder.clear")        # a DIFFERENT section (:input) — no bleed
    ids.should contain("decoder.find-subtab")      # :tab is part of the SUB-TABS bucket (#1055)
    # 'e', the letter rename carries on all nine strips. Decoder's COMMON has no 'r' to
    # displace and could have taken the strip's own key, but four of the nine cannot —
    # registry_reach_spec pins why one spelling beats two.
    menu.entry_for('e').try(&.verb).try(&.id).should eq("decoder.rename-subtab")
    menu.entry_for('d').try(&.verb).try(&.id).should eq("decoder.duplicate-subtab")
  end

  # The chain library was once reachable only from the tab bar; the CHAIN pane is where the
  # spec being saved is on screen. Save/Load are palette-only now (#1282): `^S`/`^O` from any
  # pane, and the palette's typed search finds them from inside the CHAIN pane too.
  it "leaves Decoder's Save/Load to the palette, which finds them from inside the CHAIN pane" do
    ctx = FakeExecContext.new
    ctx.current_tab = :decoder
    registry = Gori::Verbs.registry
    menu = SpaceMenu.new(registry)

    menu.open(Gori::Verb::Scope::Decoder, :chain, ctx)
    ids = menu.entries.map(&.id)
    ids.should_not contain("decoder.save")
    ids.should_not contain("decoder.load")

    palette = Gori::Tui::PaletteState.new(registry)
    palette.capture(Gori::Tui::ActionContext.new(Gori::Verb::Scope::Decoder, :chain, true), ctx)
    "save chain".each_char { |c| palette.append(c, ctx) }
    palette.tab_count.should be > 0
    palette.results.first(palette.tab_count).map(&.id).should contain("decoder.save")
  end

  it "populates Notes' :subtab group with duplicate (content-only clone from the strip)" do
    ctx = FakeExecContext.new
    ctx.current_tab = :notes
    menu = SpaceMenu.new(Gori::Verbs.registry)

    menu.open(Gori::Verb::Scope::Notes, :subtab, ctx)
    ids = menu.entries.map(&.id)
    ids.should contain("notes.new")              # COMMON
    ids.should contain("notes.duplicate-subtab") # :subtab
    menu.entry_for('d').try(&.verb).try(&.id).should eq("notes.duplicate-subtab")
  end

  it "populates Miner's :subtab group with duplicate" do
    ctx = FakeExecContext.new
    ctx.current_tab = :miner
    menu = SpaceMenu.new(Gori::Verbs.registry)

    menu.open(Gori::Verb::Scope::Miner, :subtab, ctx)
    ids = menu.entries.map(&.id)
    ids.should contain("mine.run")              # COMMON
    ids.should contain("mine.duplicate-subtab") # :subtab
    menu.entry_for('d').try(&.verb).try(&.id).should eq("mine.duplicate-subtab")
  end

  it "offers Send to Repeater on Miner when a finding is selected" do
    ctx = FakeExecContext.new
    ctx.current_tab = :miner
    menu = SpaceMenu.new(Gori::Verbs.registry)

    menu.open(Gori::Verb::Scope::Miner, :common, ctx)
    menu.entries.map(&.id).should_not contain("mine.repeater") # no finding yet

    ctx.miner_has_issue = true
    menu.open(Gori::Verb::Scope::Miner, :common, ctx)
    menu.entries.map(&.id).should contain("mine.repeater")
    # 'R', not 'p': `fuzz.repeater` also had to move off `r` and its comment names 'R' as
    # "the letter the other tabs use for Repeater" — the two tabs with the same collision had
    # picked different answers.
    menu.entry_for('R').try(&.verb).try(&.id).should eq("mine.repeater")
    Gori::Verbs.registry["fuzz.repeater"].menu_key.should eq('R')
  end

  it "hides the scope rule edit/delete entries when no rule is selected" do
    ctx = FakeExecContext.new # scope_has_rule defaults to false
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Project, :common, ctx)

    ids = menu.entries.map(&.id)
    ids.should contain("scope.lens-toggle") # always available
    ids.should contain("scope.add-rule")    # always available
    ids.should_not contain("scope.edit-rule")
    ids.should_not contain("scope.delete-rule")
  end

  it "no-ops (empty entries) for a scope with only hidden nav verbs" do
    ctx = FakeExecContext.new
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Sidebar, :common, ctx) # tab-bar nav verbs are all hidden
    menu.entries.empty?.should be_true
  end

  it "renders a centered SPACE popup with the mnemonic key + title" do
    ctx = FakeExecContext.new
    ctx.selected = 5_i64
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Body, :common, ctx)

    backend = MemoryBackend.new(80, 24)
    body = Rect.new(0, 3, 80, 20)
    menu.render(Screen.new(backend), body)
    backend.contains?("SPACE").should be_true     # the card title
    backend.contains?("Copy flow").should be_true # an entry title

    # Centered, not corner-anchored: the card had outgrown a corner, and bottom-right it
    # covered the very columns the operator decides from (PATH / STATUS / SIZE / DUR).
    # Gutters match within the 1 cell an odd leftover cannot split.
    b = menu.box(body)
    ((b.x - body.x) - (body.right - b.right)).abs.should be <= 1
    ((b.y - body.y) - (body.bottom - b.bottom)).abs.should be <= 1
  end

  it "splits into reading-order columns when one column will not fit, and never strands a header" do
    ctx = FakeExecContext.new
    ctx.selected = 5_i64
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Body, :common, ctx)
    menu.entries.size.should be > SpaceMenu::MAX_ROWS # more entries than one column holds

    body = Rect.new(0, 0, 100, 26)
    b = menu.box(body)
    b.h.should be <= body.h
    backend = MemoryBackend.new(100, 26)
    menu.render(Screen.new(backend), body)

    # Nothing clipped: the first and last entries of the LAST band are both on screen,
    # which is only possible once a second column exists.
    backend.contains?("Open flow detail").should be_true # first band (VIEW)
    backend.contains?("Clear history").should be_true    # last band (WIPE)
    backend.contains?("▼").should be_false               # …and no scrolling was needed

    # Every band header that renders has at least one of its entries on the SAME row or
    # below it in the same column — i.e. no header alone at a column's last row.
    interior = (1...(b.h - 1)).map { |i| backend.row(b.y + i) }
    last_row = interior.last
    Gori::Tui::SpaceMenu::GROUP_LABELS.each_value do |label|
      last_row.includes?("─ #{label} ─").should be_false
    end
  end

  # The semantic axis must be purely additive: it subdivides what `section` already
  # selected and NEVER gates what is reachable. A half-tagged scope is the risky case —
  # an untagged verb must keep a home rather than vanish between the bands.
  it "subdivides a bucket into semantic bands, keeping untagged verbs under the bucket label" do
    reg = Gori::Verb::Registry.new
    [{'a', :view}, {'b', :view}, {'c', :send}, {'d', :danger}].each_with_index do |(key, group), i|
      reg.register(Gori::Verb::Definition.new(
        "demo.tagged.#{i}", "Tagged #{key}", "x", Gori::Verb::Scope::Body,
        mnemonic: key, group: group) { |_| nil })
    end
    # Deliberately left :none — the half-tagged case.
    reg.register(Gori::Verb::Definition.new(
      "demo.untagged", "Untagged one", "x", Gori::Verb::Scope::Body,
      mnemonic: 'z') { |_| nil })

    menu = SpaceMenu.new(reg)
    menu.open(Gori::Verb::Scope::Body, :common, FakeExecContext.new)

    # Nothing dropped, and the bands are in GROUP_ORDER with the leftovers ahead of DANGER:
    # a destructive band closes the card even when the rest of the bucket is untagged.
    menu.entries.size.should eq(5)
    menu.entries.map(&.id).should eq(["demo.tagged.0", "demo.tagged.1", "demo.tagged.2",
                                      "demo.untagged", "demo.tagged.3"])
    menu.entry_for('z').try(&.verb).try(&.id).should eq("demo.untagged")

    backend = MemoryBackend.new(60, 30)
    menu.render(Screen.new(backend), Rect.new(0, 0, 60, 28))
    backend.contains?("─ VIEW ─").should be_true
    backend.contains?("─ SEND ─").should be_true
    backend.contains?("─ DANGER ─").should be_true
    backend.contains?("─ COMMON ─").should be_true # the untagged leftover's home
    backend.contains?("Untagged one").should be_true
  end

  it "leaves a fully untagged scope byte-identical to the pre-grouping flat list" do
    reg = Gori::Verb::Registry.new
    4.times do |i|
      reg.register(Gori::Verb::Definition.new(
        "demo.#{i}", "Item #{i}", "x", Gori::Verb::Scope::Body,
        mnemonic: ('a'.ord + i).unsafe_chr) { |_| nil })
    end
    menu = SpaceMenu.new(reg)
    menu.open(Gori::Verb::Scope::Body, :common, FakeExecContext.new)

    backend = MemoryBackend.new(60, 30)
    menu.render(Screen.new(backend), Rect.new(0, 0, 60, 28))
    backend.contains?("Item 0").should be_true
    backend.contains?("─").should be_true           # the card border, yes
    backend.contains?("─ COMMON ─").should be_false # but no header row at all
    Gori::Tui::SpaceMenu::GROUP_LABELS.each_value do |label|
      backend.contains?("─ #{label} ─").should be_false
    end
  end

  it "keeps the single scrolling column on a terminal too short to split" do
    ctx = FakeExecContext.new
    ctx.selected = 5_i64
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Body, :common, ctx)

    backend = MemoryBackend.new(40, 8)
    menu.render(Screen.new(backend), Rect.new(0, 0, 40, 6))
    backend.contains?("▼").should be_true # still the pre-column vertical-scroll path
  end

  # ↑/↓ walk the whole list in reading order; ←/→ is the across axis the column layout
  # implies. Before this, an arrow key that wasn't up/down fell through to the "unmapped
  # leader key" branch and DISMISSED the menu.
  it "moves the selection across columns with move_column, landing only on real entries" do
    ctx = FakeExecContext.new
    ctx.selected = 5_i64
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Body, :common, ctx)

    body = Rect.new(0, 0, 100, 26) # wide + tall enough to split into columns
    first = menu.selected_verb.try(&.id)

    menu.move_column(1, body)
    right = menu.selected_verb.try(&.id)
    right.should_not eq(first) # actually moved
    right.should_not be_nil    # …onto a real entry, not a header or a filler

    menu.move_column(-1, body)
    menu.selected_verb.try(&.id).should eq(first) # and back

    # Clamped at the outer columns rather than wrapping or going out of range.
    menu.move_column(-1, body)
    menu.selected_verb.try(&.id).should eq(first)
    8.times { menu.move_column(1, body) }
    menu.selected_verb.should_not be_nil
  end

  it "leaves move_column inert when the popup is a single column" do
    ctx = FakeExecContext.new
    ctx.selected = 5_i64
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Body, :common, ctx)

    narrow = Rect.new(0, 0, 40, 6) # the short/narrow single-column scroll path
    before = menu.selected_verb.try(&.id)
    menu.move_column(1, narrow)
    menu.selected_verb.try(&.id).should eq(before)
    menu.move_column(-1, narrow)
    menu.selected_verb.try(&.id).should eq(before)
  end

  # Runner#click_space_menu keys off BOTH of these: row_at nil + inside the box ⇒ inert,
  # row_at nil + outside ⇒ dismiss. Centering made this load-bearing (the card now sits
  # over the list and carries header rows the operator can plausibly click), so pin the
  # two predicates the Runner relies on.
  it "reports its box so a click inside it can be told from a click outside" do
    ctx = FakeExecContext.new
    ctx.selected = 5_i64
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Body, :common, ctx)

    body = Rect.new(0, 0, 100, 26)
    b = menu.box(body)
    b.contains?(b.x + 2, b.y + 1).should be_true # a header row: inside, but row_at is nil
    menu.row_at(body, b.x + 2, b.y + 1).should be_nil
    b.contains?(body.x, body.y).should be_false # the body's corner is outside the card
  end

  it "does not make a header row or a column-break filler clickable" do
    ctx = FakeExecContext.new
    ctx.selected = 5_i64
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Body, :common, ctx)

    body = Rect.new(0, 0, 100, 26)
    b = menu.box(body)
    # The first interior row of column 1 is the VIEW header (see the grouped render).
    menu.row_at(body, b.x + 2, b.y + 1).should be_nil
    # …and every cell that DOES resolve maps to a real entry index.
    (1...(b.h - 1)).each do |i|
      if idx = menu.row_at(body, b.x + 2, b.y + i)
        idx.should be < menu.entries.size
      end
    end
  end

  it "scrolls to keep the selection on-screen when the popup is shorter than the list" do
    ctx = FakeExecContext.new
    ctx.selected = 5_i64
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Body, :common, ctx)
    menu.entries.size.should be > 4 # Body has ~10 entries

    last = menu.entries.last.title
    first = menu.entries.first.title
    menu.move(menu.entries.size) # clamp to the last entry

    backend = MemoryBackend.new(40, 8)
    menu.render(Screen.new(backend), Rect.new(0, 0, 40, 6)) # short body → only ~4 rows fit
    backend.contains?(last).should be_true                  # scrolled into view
    backend.contains?(first).should be_false                # the top entries scrolled off
  end

  # A terminal that GROWS under an open card: the old offset stayed, so the taller card drew
  # the last rows over blank lines with the rest scrolled away.
  it "drops a stale scroll offset when the terminal grows" do
    ctx = FakeExecContext.new
    ctx.selected = 5_i64
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Body, :common, ctx)
    menu.move(menu.entries.size)
    menu.render(Screen.new(MemoryBackend.new(40, 8)), Rect.new(0, 0, 40, 6)) # scrolled to the tail
    backend = MemoryBackend.new(120, 40)
    menu.render(Screen.new(backend), Rect.new(0, 0, 120, 40))
    backend.contains?(menu.entries.first.title).should be_true
    backend.contains?(menu.entries.last.title).should be_true
  end

  it "grows past the old 12-row cap to fit a busy scope without scrolling (History Body has 13)" do
    # ctx-independent: 15 synthetic entries on a tall body. Old MAX_ROWS=12 clamped the
    # popup to 14 rows (scrolling 3 off); now it grows to fit all 15 (cap 16).
    reg = Gori::Verb::Registry.new
    15.times do |i|
      reg.register(Gori::Verb::Definition.new(
        "demo.#{i}", "Item #{i}", "x", Gori::Verb::Scope::Body, mnemonic: ('a'.ord + i).unsafe_chr) { |_| nil })
    end
    menu = SpaceMenu.new(reg)
    menu.open(Gori::Verb::Scope::Body, :common, FakeExecContext.new)
    menu.entries.size.should eq(15)

    b = menu.box(Rect.new(0, 0, 60, 40)) # tall body — height is entry-bound, not body-bound
    b.h.should eq(15 + 2)                # all 15 rows + frame; the old cap would have clamped to 14

    backend = MemoryBackend.new(60, 40)
    menu.render(Screen.new(backend), Rect.new(0, 0, 60, 40))
    backend.contains?("Item 0").should be_true  # first entry shown
    backend.contains?("Item 14").should be_true # AND the last — nothing clipped
    backend.contains?("▼").should be_false      # so no scroll marker
  end

  it "still draws the scroll marker when the boundary viewport row lands on a group header" do
    reg = Gori::Verb::Registry.new
    2.times do |i|
      reg.register(Gori::Verb::Definition.new(
        "demo.common.#{i}", "Common #{i}", "x", Gori::Verb::Scope::Body,
        mnemonic: ('a'.ord + i).unsafe_chr) { |_| nil }) # default section: :common
    end
    5.times do |i|
      reg.register(Gori::Verb::Definition.new(
        "demo.section.#{i}", "Section #{i}", "x", Gori::Verb::Scope::Body,
        mnemonic: ('k'.ord + i).unsafe_chr, section: :demo) { |_| nil })
    end
    menu = SpaceMenu.new(reg)
    menu.open(Gori::Verb::Scope::Body, :demo, FakeExecContext.new)

    # display_rows: [header COMMON, Common 0, Common 1, header DEMO, Section 0..4]
    # (9 rows). A 6-row body clamps the box to h=6 → viewport=4, so the visible
    # window is rows 0..3 — row 3 (the LAST visible row) is the DEMO header, and
    # "more below" is true (5 more rows past it). The ▼ affordance must still show
    # there — it was previously swallowed by the header branch's early `next`.
    backend = MemoryBackend.new(40, 8)
    menu.render(Screen.new(backend), Rect.new(0, 0, 40, 6))
    backend.contains?("─ DEMO ─").should be_true # confirms the header IS at that row
    backend.contains?("▼").should be_true
  end

  it "draws a ▼ scroll marker when entries are hidden below (short terminal)" do
    ctx = FakeExecContext.new
    ctx.selected = 5_i64
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Body, :common, ctx) # selection at the top → list clipped at the bottom

    backend = MemoryBackend.new(40, 8)
    menu.render(Screen.new(backend), Rect.new(0, 0, 40, 6)) # ~4 rows fit, 13 entries
    backend.contains?("▼").should be_true                   # "more below" affordance is visible
    backend.contains?("▲").should be_false                  # nothing hidden above at the top
  end

  # Per menu scope, any verb with NO chord at all must carry a mnemonic (else it's
  # unreachable by ANY single key — the oversight this guards). A verb whose only
  # chord is ctrl/shift (e.g. Repeater's ^X/^S/^L toggles, rebindable since the
  # hotkeys feature) legitimately has no single-key handle and is just excluded
  # from the menu. Reads the registry directly to bypass the ctx-gated available?,
  # so coverage is exhaustive.
  #
  # Key collisions are checked PER DISPLAYABLE VIEW (COMMON ∪ one section) rather
  # than scope-wide: sections never render together (SpaceMenu#open shows at most
  # COMMON + one context group), so two DIFFERENT sections may legitimately reuse a
  # key (e.g. Repeater's :target 's' and :tab 's') — only a clash WITHIN a view is a
  # real collision. Mirrors Registry#validate_menu_keys! (registry.cr) as an
  # independent spec-level check.
  it "gives every chordless menu verb a mnemonic, and never collides keys within a displayable view (COMMON ∪ one section)" do
    registry = Gori::Verbs.registry
    menu_scopes = [
      Gori::Verb::Scope::Body, Gori::Verb::Scope::Repeater, Gori::Verb::Scope::Issues,
      Gori::Verb::Scope::Comparer, Gori::Verb::Scope::Fuzzer, Gori::Verb::Scope::Intercept,
      Gori::Verb::Scope::HistoryDetail, Gori::Verb::Scope::IssuesDetail,
      Gori::Verb::Scope::Project, Gori::Verb::Scope::ProjectDesc,
      Gori::Verb::Scope::Decoder, Gori::Verb::Scope::Notes,
      Gori::Verb::Scope::Sitemap,
      Gori::Verb::Scope::Miner, Gori::Verb::Scope::Probe, Gori::Verb::Scope::ProbeDetail,
    ]
    no_collision = ->(view : Array(Gori::Verb::Definition)) {
      keys = view.compact_map(&.menu_key)
      keys.uniq.size.should eq(keys.size) # no two entries in this view collide on one key
    }
    menu_scopes.each do |scope|
      verbs = registry.select { |v| v.scope == scope && !v.hidden? }
      # chordless ⇒ keyed (or in a family), unless the palette lists it instead (#1282)
      verbs.select(&.chords.empty?).reject(&.palette_only?).all?(&.menu_listed?).should be_true

      common = verbs.select { |v| v.section == :common }
      no_collision.call(common)
      sections = verbs.map(&.section).uniq.reject { |s| s == :common }
      sections.each { |section| no_collision.call(common + verbs.select { |v| v.section == section }) }
    end
  end

  # Registry#validate_menu_keys! turns the convention above into a BOOT-TIME invariant:
  # Verbs.registry calls it, so a colliding menu key crashes at startup instead of
  # silently shadowing a verb (SpaceMenu#verb_for is a first-match find).
  describe "Registry#validate_menu_keys!" do
    it "passes on the shipped registry" do
      Gori::Verbs.registry.validate_menu_keys! # builds + re-checks; must not raise
    end

    it "raises on two verbs sharing a menu key WITHIN one scope" do
      reg = Gori::Verb::Registry.new
      reg.register(Gori::Verb::Definition.new("demo.a", "demo:a", "first",
        Gori::Verb::Scope::Body, [Gori::Verb::Chord.new("z")]) { |_| nil })
      reg.register(Gori::Verb::Definition.new("demo.b", "demo:b", "second",
        Gori::Verb::Scope::Body, mnemonic: 'z') { |_| nil }) # derives the same 'z'
      expect_raises(Gori::Error, /space-menu key collision/) { reg.validate_menu_keys! }
    end

    # A palette-only verb draws no row (#1282), so its chord-derived letter claims nothing: the
    # same pair as above passes once the second verb is placed in the palette.
    it "ignores a palette-only verb" do
      reg = Gori::Verb::Registry.new
      reg.register(Gori::Verb::Definition.new("demo.a", "demo:a", "first",
        Gori::Verb::Scope::Body, [Gori::Verb::Chord.new("z")]) { |_| nil })
      reg.register(Gori::Verb::Definition.new("demo.b", "demo:b", "second",
        Gori::Verb::Scope::Body, [Gori::Verb::Chord.new("z")], menu: :palette) { |_| nil })
      reg["demo.b"].menu_key.should be_nil
      reg["demo.b"].menu_listed?.should be_false
      reg.validate_menu_keys!
      reg.validate_intents!
    end

    # A pane view folds the SUB-TABS bucket into Sub-tabs… on `T` (#1274 Decision 8): a pane
    # row on `T` collides with it, a pane row on another strip letter no longer does, and a
    # pinned strip row keeps its level-1 letter in the pane view too.
    it "checks a pane view against the Sub-tabs… row and the bucket's pinned rows" do
      strip = ->(id : String, key : Char, pinned : Bool) {
        Gori::Verb::Definition.new(id, id, id, Gori::Verb::Scope::Jwt, mnemonic: key, section: :subtab,
          pinned: pinned) { |_| nil }
      }
      pane = ->(id : String, key : Char) {
        Gori::Verb::Definition.new(id, id, id, Gori::Verb::Scope::Jwt, mnemonic: key, section: :output) { |_| nil }
      }
      reg = Gori::Verb::Registry.new
      reg.register(strip.call("demo.new", 'n', false))
      reg.register(pane.call("demo.pane", 'n'))
      reg.validate_menu_keys! # `n` is inside the card from the pane
      reg.validate_intents!

      reg = Gori::Verb::Registry.new
      reg.register(strip.call("demo.new", 'n', false))
      reg.register(pane.call("demo.pane", 'T'))
      expect_raises(Gori::Error, /'T' claimed by both .*family:subtabs/) { reg.validate_menu_keys! }

      reg = Gori::Verb::Registry.new
      reg.register(strip.call("demo.paste", 'U', true))
      reg.register(pane.call("demo.pane", 'U'))
      expect_raises(Gori::Error, /'U' claimed by both demo.pane and demo.paste in Jwt\/output/) { reg.validate_menu_keys! }
    end

    it "allows the same menu key across DIFFERENT scopes (scoped menu, deliberate reuse)" do
      reg = Gori::Verb::Registry.new
      reg.register(Gori::Verb::Definition.new("demo.a", "demo:a", "first",
        Gori::Verb::Scope::Body, [Gori::Verb::Chord.new("z")]) { |_| nil })
      reg.register(Gori::Verb::Definition.new("demo.b", "demo:b", "second",
        Gori::Verb::Scope::Repeater, [Gori::Verb::Chord.new("z")]) { |_| nil })
      reg.validate_menu_keys! # cross-scope reuse must not raise
    end

    it "ignores hidden verbs (not shown in the menu, so their key can't collide)" do
      reg = Gori::Verb::Registry.new
      reg.register(Gori::Verb::Definition.new("demo.a", "demo:a", "shown",
        Gori::Verb::Scope::Body, [Gori::Verb::Chord.new("z")]) { |_| nil })
      reg.register(Gori::Verb::Definition.new("demo.hidden", "demo:hidden", "hidden",
        Gori::Verb::Scope::Body, [Gori::Verb::Chord.new("z")], hidden: true) { |_| nil })
      reg.validate_menu_keys! # the hidden verb never fronts a menu key
    end
  end
end

# "Send selection to…" is registered per selection-capable scope, gated on an active
# selection, and shares the mnemonic 'S' — the parallel of the clear-selection verbs.
describe "send-to verbs" do
  # {verb id, scope} for every selection-capable source view.
  send_to = {
    "notes.send-to"    => Gori::Verb::Scope::Notes,
    "repeater.send-to" => Gori::Verb::Scope::Repeater,
    "fuzzer.send-to"   => Gori::Verb::Scope::Fuzzer,
    "decoder.send-to"  => Gori::Verb::Scope::Decoder,
    "issue.send-to"    => Gori::Verb::Scope::IssuesDetail,
    "project.send-to"  => Gori::Verb::Scope::ProjectDesc,
    "detail.send-to"   => Gori::Verb::Scope::HistoryDetail,
  }

  it "registers a send-to verb (mnemonic 'S') in every selection-capable scope" do
    registry = Gori::Verbs.registry
    send_to.each do |id, scope|
      v = registry.find { |d| d.id == id }
      v.should_not be_nil
      v.not_nil!.scope.should eq(scope)
      v.not_nil!.menu_key.should eq('S')
    end
  end

  it "shows only when a selection is active" do
    registry = Gori::Verbs.registry
    ctx = FakeExecContext.new
    v = registry.find { |d| d.id == "notes.send-to" }.not_nil!
    ctx.selection_active = false
    v.available?(ctx).should be_false
    ctx.selection_active = true
    v.available?(ctx).should be_true
  end

  it "dispatches send_to_open when invoked" do
    registry = Gori::Verbs.registry
    ctx = FakeExecContext.new
    registry.find { |d| d.id == "notes.send-to" }.not_nil!.call(ctx)
    ctx.send_to_opened.should be_true
  end
end

# The decision this pins (#1055): on a tab with a sub-tab strip there is ONE space menu,
# whatever level opened it. The strip's verbs used to be a context section like any other
# — visible only with the strip focused — so from a body pane the operator had to walk
# focus up a level before `space` would even offer "close this sub-tab". With numbered tab
# jumps landing anywhere, what `space` offers must not depend on which row the cursor is on.
# Since #1274 Decision 8 a pane view draws the bucket as ONE row, Sub-tabs… on `T`, whose
# card holds the same rows on the same letters; with the strip itself focused it stays
# expanded, since the strip is the context there.
# scope, the tab symbol, and one body-pane section each tab actually reports.
STRIP_TABS = [
  {Gori::Verb::Scope::Repeater, :repeater, :request},
  {Gori::Verb::Scope::Fuzzer, :fuzzer, :template},
  {Gori::Verb::Scope::Miner, :miner, :results},
  {Gori::Verb::Scope::Sequencer, :sequencer, :common},
  {Gori::Verb::Scope::Decoder, :decoder, :input},
  {Gori::Verb::Scope::Jwt, :jwt, :input},
  {Gori::Verb::Scope::Cookie, :cookie, :input},
  {Gori::Verb::Scope::Comparer, :comparer, :common},
  {Gori::Verb::Scope::Notes, :notes, :common},
]

private def strip_ctx(tab : Symbol) : FakeExecContext
  ctx = FakeExecContext.new
  ctx.current_tab = tab
  ctx.repeater_tab_count = 2
  ctx.subtab_search_tab_count = 2 # ≥2 arms the strip's search/filter and mark-all
  ctx.subtab_marks = 1            # …and Clear marks
  ctx
end

# Every id in `:subtab` / `:tab` for this scope that the context makes available — the
# bucket's full contents, computed from the registry rather than re-listed per tab.
private def strip_ids(scope, ctx) : Array(String)
  Gori::Verbs.registry.select do |v|
    v.scope == scope && !v.hidden? && v.menu_key &&
      Gori::Verb::Registry::SUBTAB_SECTIONS.includes?(v.section) && v.available?(ctx)
  end.map(&.id)
end

describe "the SUB-TABS bucket, on every strip and from every focus level" do
  STRIP_TABS.each do |(scope, tab, pane)|
    it "offers #{tab}'s sub-tab verbs from the BODY in Sub-tabs…, and expanded on the strip" do
      ctx = strip_ctx(tab)
      wanted = strip_ids(scope, ctx)
      wanted.should_not be_empty # every one of the nine has a strip bucket

      menu = SpaceMenu.new(Gori::Verbs.registry)
      menu.open(scope, pane, ctx, subtabs: true)
      body_ids = menu.entries.map(&.id)
      body_ids.should contain("family:subtabs")
      # Only a pinned row keeps a level-1 row in the pane view.
      wanted.each { |id| body_ids.includes?(id).should eq(Gori::Verbs.registry[id].pinned?) }
      menu.activate(menu.entry_for('T'))
      card = menu.entries
      card.map(&.id).sort!.should eq(wanted.sort)
      card.each { |e| e.menu_key.should eq(Gori::Verbs.registry[e.id].menu_key) } # the strip's own letters
      menu.card_title.should start_with("SPACE › SUB-TABS")

      # …and from the strip it is the same bucket with one fewer: no pane section joins it.
      menu.open(scope, :subtab, ctx, subtabs: true)
      strip = menu.entries.map(&.id)
      wanted.each { |id| strip.should contain(id) }
      strip.should_not contain("family:subtabs")
      strip.each do |id|
        next if id.starts_with?("family:") # a family row files under a member's bucket
        s = Gori::Verbs.registry[id].section
        (s == :common || Gori::Verb::Registry::SUBTAB_SECTIONS.includes?(s)).should be_true
      end
    end

    it "labels #{tab}'s bucket SUB-TABS and keeps the banner naming the focused pane" do
      ctx = strip_ctx(tab)
      menu = SpaceMenu.new(Gori::Verbs.registry)
      backend = MemoryBackend.new(110, 40)
      menu.open(scope, pane, ctx, subtabs: true)
      menu.render(Screen.new(backend), Rect.new(0, 0, 110, 38))
      backend.contains?("SUB-TABS").should be_true
      # The card title still names the FOCUS AREA (or the mark banner) — unchanged.
      backend.contains?("SPACE").should be_true
    end
  end

  it "keeps Paste cURL one key away in the Repeater's panes, and `T T` still marks every sub-tab" do
    ctx = strip_ctx(:repeater)
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Repeater, :request, ctx, subtabs: true)
    menu.entry_for('U').try(&.verb).try(&.id).should eq("repeater.paste-curl") # pinned: level 1 as well
    menu.activate(menu.entry_for('T')).should be_nil                           # the old `space T` opens the card
    menu.entry_for('T').try(&.verb).try(&.id).should eq("repeater.subtab-mark-all")
    menu.entry_for('U').try(&.verb).try(&.id).should eq("repeater.paste-curl")
    menu.entry_for('t').try(&.verb).try(&.id).should eq("repeater.subtab-mark")
    menu.entry_for('g').try(&.verb).try(&.id).should eq("repeater.tag-subtab")
    menu.back.should be_true
    menu.entry_for('t').try(&.verb).should be_nil # the pane's own letters are its own again
  end

  it "marks the active sub-tab from the Sub-tabs… card on all nine tabs, the strip's `t`" do
    STRIP_TABS.each do |(scope, tab, pane)|
      ctx = strip_ctx(tab)
      menu = SpaceMenu.new(Gori::Verbs.registry)
      menu.open(scope, pane, ctx, subtabs: true)
      menu.activate(menu.entry_for('T'))
      verb = menu.entry_for('t').try(&.verb).not_nil!
      verb.id.should end_with(".subtab-mark")
      verb_intents(Gori::Verbs.registry, verb.id).should eq([:subtab_mark_toggle])
    end
  end

  it "gives the bucket the same letter for the same intent on all nine tabs" do
    reg = Gori::Verbs.registry
    by_intent = Hash(String, Set(Char)).new { |h, k| h[k] = Set(Char).new }
    STRIP_TABS.each do |(scope, tab, _)|
      ctx = strip_ctx(tab)
      strip_ids(scope, ctx).each do |id|
        v = reg[id]
        intent = id.split('.').last.sub("-subtabs", "").sub("-subtab", "").sub("subtab-", "")
        by_intent[intent] << v.menu_key.not_nil!
      end
    end
    # One letter per intent, across every strip that has that intent at all.
    by_intent.each do |intent, keys|
      keys.size.should eq(1), "#{intent} is spelled #{keys.to_a.sort.join('/')} across the nine strips"
    end
    by_intent["new"].should eq(Set{'n'})
    by_intent["close"].should eq(Set{'w'})
    by_intent["duplicate"].should eq(Set{'d'})
    by_intent["rename"].should eq(Set{'e'})
    by_intent["find"].should eq(Set{'f'})
    by_intent["filter"].should eq(Set{'/'})
    by_intent["mark"].should eq(Set{'t'})
    by_intent["mark-all"].should eq(Set{'T'})
    by_intent["mark-clear"].should eq(Set{'N'})
  end

  it "teaches ^N / ^W beside the rows that own them" do
    # The chords are on the verbs (and in Hotkeys::FIXED_IDS, since Runner#handle_key claims
    # them before the keymap) precisely so the menu can name them — a row the operator can
    # only reach through the menu teaches nothing about the chord that does it faster.
    reg = Gori::Verbs.registry
    ctrl_n = Gori::Verb::Chord.new("n", ctrl: true)
    ctrl_w = Gori::Verb::Chord.new("w", ctrl: true)
    %w[repeater.new fuzz.new decoder.new jwt.new cookie.new notes.new comparer.new].each do |id|
      reg[id].chords.should contain(ctrl_n)
      Gori::Hotkeys::FIXED_IDS.includes?(id).should be_true
    end
    %w[repeater.close-subtab fuzz.close-subtab mine.close-subtab sequence.close-subtab
      decoder.close jwt.close cookie.close notes.close comparer.close-subtab].each do |id|
      reg[id].chords.should contain(ctrl_w)
      Gori::Hotkeys::FIXED_IDS.includes?(id).should be_true
    end
  end

  it "still offers New when the strip is not drawn at all" do
    # The bucket keys off the SCOPE having a sub-tab family, not off the strip being on
    # screen: a Repeater with no sessions open draws no strip, and that is precisely the
    # state `New repeater request` exists for.
    ctx = FakeExecContext.new
    ctx.current_tab = :repeater
    ctx.repeater_tab_count = 0 # no chips, so no strip
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Repeater, :common, ctx, subtabs: true)
    card = subtabs_card_ids(menu)
    card.should contain("repeater.new")
    # …and the rows that genuinely need a chip stay out, on their own availability gates.
    card.should_not contain("repeater.duplicate-subtab")
    menu.open(Gori::Verb::Scope::Repeater, :subtab, ctx, subtabs: true)
    menu.entry_for('n').try(&.verb).try(&.id).should eq("repeater.new")
  end

  it "keeps every displayable view collision-free on all three OS profiles" do
    # `Registry#validate_menu_keys!` runs at build time, and a view is now COMMON ∪ SUB-TABS
    # ∪ one pane section. The OS profiles substitute CHORDS, never mnemonics, so a menu key
    # cannot differ by profile — building the registry under each is what proves it.
    %w[darwin linux windows].each do |os|
      Gori::Settings.keymap_os = os
      Gori::Verbs.registry.should_not be_nil
    end
  ensure
    Gori::Settings.keymap_os = "auto"
  end
end

# The two-level menu (#1274 WP9) against a synthetic registry: a `Verb::Family` draws as one
# row, its key descends, and esc/⌫ come back (`SpaceMenu#back`). The Runner's key path is a
# thin wrapper over `activate` / `back` / `sticky_point` + `resume`, which is why those are
# what is pinned here.
private def family_menu(*, members_available : Bool = true, sticky : Bool = false,
                        member_section : Symbol = :common) : {SpaceMenu, Gori::Verb::Family, FakeExecContext}
  reg = Gori::Verb::Registry.new
  family = Gori::Verb::Family.new(:send, "Send to…", '>', :send,
    [{:to_a, 'a'}, {:to_b, 'b'}, {:to_c, 'c'}], sticky: sticky)
  reg.register_family(family)
  gate = ->(_c : Gori::Verb::ExecContext) { members_available }
  reg.register(Gori::Verb::Definition.new("demo.view", "Look", "x", Gori::Verb::Scope::Body,
    mnemonic: 'v', group: :view) { |_| nil })
  reg.register(Gori::Verb::Definition.new("demo.scan", "Scan", "x", Gori::Verb::Scope::Body,
    mnemonic: 's', group: :send) { |_| nil })
  # Registered out of table order: level 2 still lists a, b, c.
  reg.register(Gori::Verb::Definition.new("demo.b", "To B", "x", Gori::Verb::Scope::Body,
    section: member_section, intent: :to_b, available: gate) { |_| nil })
  reg.register(Gori::Verb::Definition.new("demo.a", "To A", "x", Gori::Verb::Scope::Body,
    section: member_section, intent: :to_a, available: gate) { |_| nil })
  reg.register(Gori::Verb::Definition.new("demo.c", "To C", "x", Gori::Verb::Scope::Body,
    section: member_section, intent: :to_c, available: ->(_c : Gori::Verb::ExecContext) { false }) { |_| nil })
  reg.register(Gori::Verb::Definition.new("demo.req", "Pane thing", "x", Gori::Verb::Scope::Body,
    mnemonic: 'q', section: :request) { |_| nil })
  ctx = FakeExecContext.new
  menu = SpaceMenu.new(reg)
  menu.open(Gori::Verb::Scope::Body, :request, ctx)
  {menu, family, ctx}
end

private def render_menu(menu : SpaceMenu) : MemoryBackend
  backend = MemoryBackend.new(80, 30)
  menu.render(Screen.new(backend), Rect.new(0, 0, 80, 28))
  backend
end

describe "the space menu's verb families (#1274 WP9)" do
  it "pins the family bands to the menu's own" do
    (Gori::Tui::SpaceMenu::GROUP_ORDER + [:none]).to_set.should eq(Gori::Verb::Family::BANDS.to_set)
  end

  it "draws a family's members as ONE row, on the family key, in the family's band" do
    menu, _, _ = family_menu
    row = menu.entry_for('>').not_nil!
    row.family?.should be_true
    row.id.should eq("family:send")
    menu.entry_for('>').try(&.verb).should be_nil # a family key runs nothing
    %w[demo.a demo.b demo.c].each { |id| menu.entries.map(&.id).should_not contain(id) }
    menu.entry_for('a').try(&.verb).should be_nil # members have no level-1 letter

    screen = render_menu(menu)
    screen.contains?("─ SEND ─").should be_true
    screen.contains?("Send to…").should be_true
    screen.contains?("›").should be_true # the row says it opens a card
  end

  it "leaves an untagged bucket header-free, the family row an untagged row in it" do
    reg = Gori::Verb::Registry.new
    reg.register_family(Gori::Verb::Family.new(:send, "Send to…", '>', :send, [{:to_a, 'a'}]))
    reg.register(Gori::Verb::Definition.new("demo.run", "Run", "x", Gori::Verb::Scope::Body, mnemonic: 'r') { |_| nil })
    reg.register(Gori::Verb::Definition.new("demo.a", "To A", "x", Gori::Verb::Scope::Body, intent: :to_a) { |_| nil })
    reg.register(Gori::Verb::Definition.new("demo.stop", "Stop", "x", Gori::Verb::Scope::Body, mnemonic: 's') { |_| nil })
    menu = SpaceMenu.new(reg)
    menu.open(Gori::Verb::Scope::Body, :common, FakeExecContext.new)
    menu.entries.map(&.id).should eq(["demo.run", "family:send", "demo.stop"])
    menu.entry_for('>').not_nil!.group.should eq(:none)
    screen = render_menu(menu)
    screen.contains?("─ SEND ─").should be_false
    screen.contains?("─ COMMON ─").should be_false
    screen.contains?("Send to…").should be_true
  end

  it "puts the family row in its band when another row of the bucket is in that band" do
    reg = Gori::Verb::Registry.new
    reg.register_family(Gori::Verb::Family.new(:send, "Send to…", '>', :send, [{:to_a, 'a'}]))
    reg.register(Gori::Verb::Definition.new("demo.look", "Look", "x", Gori::Verb::Scope::Body,
      mnemonic: 'v', group: :view) { |_| nil })
    reg.register(Gori::Verb::Definition.new("demo.a", "To A", "x", Gori::Verb::Scope::Body, intent: :to_a) { |_| nil })
    reg.register(Gori::Verb::Definition.new("demo.run", "Run", "x", Gori::Verb::Scope::Body, mnemonic: 'r') { |_| nil })
    reg.register(Gori::Verb::Definition.new("demo.scan", "Scan", "x", Gori::Verb::Scope::Body,
      mnemonic: 's', group: :send) { |_| nil })
    menu = SpaceMenu.new(reg)
    menu.open(Gori::Verb::Scope::Body, :common, FakeExecContext.new)
    menu.entry_for('>').not_nil!.group.should eq(:send)
    menu.entries.map(&.id).should eq(["demo.look", "family:send", "demo.scan", "demo.run"]) # VIEW, SEND, then the leftovers
    screen = render_menu(menu)
    screen.contains?("─ VIEW ─").should be_true
    screen.contains?("─ SEND ─").should be_true
  end

  it "keeps the family row out of a band it would hold alone (#1295)" do
    # ProbeDetail's shape: the bucket is banded (a DANGER row), but nothing else is in SEND.
    # A `─ SEND ─` over the one family row is a header over nothing; the row joins the
    # untagged leftovers instead, beside its pinned member.
    reg = Gori::Verb::Registry.new
    reg.register_family(Gori::Verb::Family.new(:send, "Send to…", '>', :send, [{:to_a, 'a'}, {:to_b, 'b'}]))
    reg.register(Gori::Verb::Definition.new("demo.a", "To A", "x", Gori::Verb::Scope::Body,
      mnemonic: 'r', intent: :to_a, pinned: true) { |_| nil })
    reg.register(Gori::Verb::Definition.new("demo.b", "To B", "x", Gori::Verb::Scope::Body, intent: :to_b) { |_| nil })
    reg.register(Gori::Verb::Definition.new("demo.del", "Delete", "x", Gori::Verb::Scope::Body,
      mnemonic: 'd', group: :danger) { |_| nil })
    menu = SpaceMenu.new(reg)
    menu.open(Gori::Verb::Scope::Body, :common, FakeExecContext.new)
    menu.entry_for('>').not_nil!.group.should eq(:none)
    menu.entries.map(&.id).should eq(["demo.a", "family:send", "demo.del"])
    screen = render_menu(menu)
    screen.contains?("─ SEND ─").should be_false
    screen.contains?("─ DANGER ─").should be_true

    # A pinned member in the family's band is a row of that band: the family row joins it.
    reg2 = Gori::Verb::Registry.new
    reg2.register_family(Gori::Verb::Family.new(:send, "Send to…", '>', :send, [{:to_a, 'a'}, {:to_b, 'b'}]))
    reg2.register(Gori::Verb::Definition.new("demo.a", "To A", "x", Gori::Verb::Scope::Body,
      mnemonic: 'r', intent: :to_a, pinned: true, group: :send) { |_| nil })
    reg2.register(Gori::Verb::Definition.new("demo.b", "To B", "x", Gori::Verb::Scope::Body, intent: :to_b) { |_| nil })
    reg2.register(Gori::Verb::Definition.new("demo.del", "Delete", "x", Gori::Verb::Scope::Body,
      mnemonic: 'd', group: :danger) { |_| nil })
    menu2 = SpaceMenu.new(reg2)
    menu2.open(Gori::Verb::Scope::Body, :common, FakeExecContext.new)
    menu2.entry_for('>').not_nil!.group.should eq(:send)
    render_menu(menu2).contains?("─ SEND ─").should be_true
  end

  it "draws Send flow to… in SEND where the tab has other sends, and beside `r` on ProbeDetail (#1295)" do
    reg = Gori::Verbs.registry
    {
      {Gori::Verb::Scope::Body, :history, :send},
      {Gori::Verb::Scope::HistoryDetail, :history, :send},
      {Gori::Verb::Scope::Sitemap, :target, :send},
      {Gori::Verb::Scope::ProbeDetail, :probe, :none},
    }.each do |(scope, tab, band)|
      ctx = FakeExecContext.new
      ctx.current_tab = tab
      ctx.selected = 1_i64
      menu = SpaceMenu.new(reg)
      menu.open(scope, :common, ctx)
      menu.entry_for('>').not_nil!.group.should eq(band), scope.to_s
    end
    menu = SpaceMenu.new(reg)
    ctx = FakeExecContext.new
    ctx.current_tab = :probe
    menu.open(Gori::Verb::Scope::ProbeDetail, :common, ctx)
    render_menu(menu).contains?("─ SEND ─").should be_false
    ids = menu.entries.map(&.id)
    ids.index("family:send_flow").should eq(ids.index("probe.repeater-flow").not_nil! + 1)
  end

  it "files the row under the first bucket that holds a member" do
    menu, _, _ = family_menu(member_section: :request)
    # COMMON holds only `v` and `s`; the members are REQUEST's, so the row sits with `q` — an
    # untagged row there, since nothing else of that bucket is in SEND (#1295).
    menu.entries.map(&.id).should eq(["demo.view", "demo.scan", "family:send", "demo.req"])
    menu.entry_for('>').not_nil!.group.should eq(:none)
    menu.entry_for('>').not_nil!.section.should eq(:request)

    common, _, _ = family_menu
    common.entry_for('>').not_nil!.section.should eq(:common)
  end

  it "files the row under COMMON when a member sits there, even if a pane member came first" do
    reg = Gori::Verb::Registry.new
    reg.register_family(Gori::Verb::Family.new(:send, "Send to…", '>', :send, [{:to_a, 'a'}, {:to_b, 'b'}]))
    reg.register(Gori::Verb::Definition.new("demo.pane", "Pane", "x", Gori::Verb::Scope::Body,
      intent: :to_a, section: :request) { |_| nil })
    reg.register(Gori::Verb::Definition.new("demo.common", "Common", "x", Gori::Verb::Scope::Body,
      intent: :to_b) { |_| nil })
    menu = SpaceMenu.new(reg)
    menu.open(Gori::Verb::Scope::Body, :request, FakeExecContext.new)
    menu.entry_for('>').not_nil!.section.should eq(:common)
    menu.activate(menu.entry_for('>'))
    menu.entries.map(&.id).should eq(["demo.pane", "demo.common"]) # both, whatever bucket they are in
  end

  it "descends on the family key: the available members, in table order, on the table's letters" do
    menu, family, _ = family_menu
    menu.activate(menu.entry_for('>')).should be_nil # descending runs nothing
    menu.level.should eq(family)
    menu.entries.map(&.id).should eq(["demo.a", "demo.b"]) # c is unavailable
    menu.entries.map(&.menu_key).should eq(['a', 'b'])
    menu.entry_for('a').try(&.verb).try(&.id).should eq("demo.a")
    menu.activate(menu.entry_for('b')).try(&.id).should eq("demo.b")
    menu.card_title.should eq("SPACE › SEND TO")
  end

  it "shows the selected row's next action, including an inert submenu and a hidden card" do
    menu, _, _ = family_menu(members_available: false)
    menu.set_selected(menu.entries.index!(&.family?))
    footer = ->(body : Rect) {
      backend = MemoryBackend.new(100, 1)
      NavigationHints.space_menu(menu, body).draw(Screen.new(backend), 0, 0, 100)
      backend.row(0).strip
    }
    body = Rect.new(0, 0, 100, 32)
    footer.call(body).should contain("Enter:Open")
    footer.call(body).should_not contain(":Column")
    menu.activate(menu.selected_entry)
    footer.call(body).should eq("Esc:Back")
    footer.call(Rect.new(0, 0, 32, 1)).should eq("Esc:Close")
  end

  it "descends on ↵ over the family row too" do
    menu, family, _ = family_menu
    menu.set_selected(menu.entries.index!(&.family?))
    menu.activate(menu.selected_entry)
    menu.level.should eq(family)
  end

  it "goes back ONE level with the level-1 selection restored, and reports false at level 1" do
    menu, _, _ = family_menu
    at = menu.entries.index!(&.family?)
    menu.set_selected(at)
    menu.activate(menu.selected_entry)
    menu.set_selected(1)
    menu.back.should be_true
    menu.level.should be_nil
    menu.selected.should eq(at)
    menu.selected_entry.not_nil!.family?.should be_true
    menu.back.should be_false # the Runner closes instead
  end

  it "draws the row even when no member is available, and lists one inert row below it" do
    menu, _, _ = family_menu(members_available: false)
    menu.entry_for('>').not_nil!.family?.should be_true # static: never decided by available?
    menu.activate(menu.entry_for('>'))
    menu.entries.size.should eq(1)
    menu.entries.first.inert?.should be_true
    menu.entries.first.menu_key.should be_nil
    menu.activate(menu.selected_entry).should be_nil # ↵ on it does nothing
    menu.entry_for('a').should be_nil                # a second key typed blind matches nothing
    render_menu(menu).contains?(Gori::Tui::SpaceMenu::INERT_TITLE).should be_true
  end

  it "never collapses a family into its lone member" do
    reg = Gori::Verb::Registry.new
    reg.register_family(Gori::Verb::Family.new(:send, "Send to…", '>', :send, [{:to_a, 'a'}]))
    reg.register(Gori::Verb::Definition.new("demo.a", "To A", "x", Gori::Verb::Scope::Body, intent: :to_a) { |_| nil })
    menu = SpaceMenu.new(reg)
    menu.open(Gori::Verb::Scope::Body, :common, FakeExecContext.new)
    menu.entries.map(&.id).should eq(["family:send"])
    menu.activate(menu.entry_for('>'))
    menu.entries.map(&.id).should eq(["demo.a"])
  end

  it "draws no row for a family the view registers no member of" do
    reg = Gori::Verb::Registry.new
    reg.register_family(Gori::Verb::Family.new(:send, "Send to…", '>', :send, [{:to_a, 'a'}]))
    reg.register(Gori::Verb::Definition.new("demo.a", "To A", "x", Gori::Verb::Scope::Body,
      intent: :to_a, section: :response) { |_| nil })
    reg.register(Gori::Verb::Definition.new("demo.q", "Q", "x", Gori::Verb::Scope::Body,
      mnemonic: 'q', section: :request) { |_| nil })
    menu = SpaceMenu.new(reg)
    menu.open(Gori::Verb::Scope::Body, :request, FakeExecContext.new)
    menu.entry_for('>').should be_nil
    menu.descend(reg.family(:send).not_nil!).should be_false
  end

  it "keeps the state banner in the level-2 breadcrumb" do
    reg = Gori::Verb::Registry.new
    reg.register_family(Gori::Verb::Family.new(:send, "Send to…", '>', :send, [{:to_a, 'a'}]))
    reg.register(Gori::Verb::Definition.new("demo.a", "To A", "x", Gori::Verb::Scope::Body, intent: :to_a) { |_| nil })
    menu = SpaceMenu.new(reg)
    menu.open(Gori::Verb::Scope::Body, :common, FakeExecContext.new, banner: "3 MARKED")
    menu.activate(menu.entry_for('>'))
    menu.card_title.should eq("SPACE › SEND TO · 3 MARKED")
    render_menu(menu).contains?("SPACE › SEND TO · 3 MARKED").should be_true
  end

  it "draws a pinned member at level 1 on its own letter AND inside the family" do
    reg = Gori::Verb::Registry.new
    reg.register_family(Gori::Verb::Family.new(:send, "Send to…", '>', :send, [{:to_a, 'a'}, {:to_b, 'b'}]))
    reg.register(Gori::Verb::Definition.new("demo.a", "To A", "x", Gori::Verb::Scope::Body,
      intent: :to_a, mnemonic: 'r', pinned: true) { |_| nil })
    reg.register(Gori::Verb::Definition.new("demo.b", "To B", "x", Gori::Verb::Scope::Body, intent: :to_b) { |_| nil })
    menu = SpaceMenu.new(reg)
    menu.open(Gori::Verb::Scope::Body, :common, FakeExecContext.new)
    menu.entry_for('r').try(&.verb).try(&.id).should eq("demo.a")
    menu.entry_for('>').not_nil!.family?.should be_true
    menu.activate(menu.entry_for('>'))
    menu.entry_for('a').try(&.verb).try(&.id).should eq("demo.a")
  end

  it "applies the context's title overrides at level 2 and to the family row" do
    menu, _, ctx = family_menu
    ctx.menu_titles["family:send"] = "Send 3 flows to…"
    ctx.menu_titles["demo.a"] = "Send 3 to A"
    menu.open(Gori::Verb::Scope::Body, :request, ctx)
    render_menu(menu).contains?("Send 3 flows to…").should be_true
    menu.activate(menu.entry_for('>'))
    render_menu(menu).contains?("Send 3 to A").should be_true
  end

  it "descends on a click on the family row" do
    menu, family, _ = family_menu
    body = Rect.new(0, 0, 80, 28)
    b = menu.box(body)
    y = (b.y...b.bottom).find { |ry| (i = menu.row_at(body, b.x + 2, ry)) && menu.entries[i].family? }.not_nil!
    menu.set_selected(menu.row_at(body, b.x + 2, y).not_nil!)
    menu.activate(menu.selected_entry) # what Runner#click_space_menu does
    menu.level.should eq(family)
  end

  it "draws each row's state in the hint column: ●/○ for on/off, a short value otherwise" do
    reg = Gori::Verb::Registry.new
    reg.register_family(Gori::Verb::Family.new(:proto, "Protocol…", 'P', :view,
      [{:p_on, 'o'}, {:p_off, 'f'}, {:p_val, 't'}], sticky: true))
    {"demo.on" => :p_on, "demo.off" => :p_off, "demo.val" => :p_val}.each do |id, intent|
      reg.register(Gori::Verb::Definition.new(id, id, "x", Gori::Verb::Scope::Body, intent: intent) { |_| nil })
    end
    ctx = FakeExecContext.new
    ctx.menu_states = {"demo.on" => "on", "demo.off" => "off", "demo.val" => "chrome"}
    menu = SpaceMenu.new(reg)
    menu.open(Gori::Verb::Scope::Body, :common, ctx)
    menu.activate(menu.entry_for('P'))
    screen = render_menu(menu)
    screen.contains?("●").should be_true
    screen.contains?("○").should be_true
    screen.contains?("chrome").should be_true
  end

  it "comes back to a STICKY family's card at the same row, and closes a plain one" do
    plain, _, _ = family_menu
    plain.activate(plain.entry_for('>'))
    plain.sticky_point.should be_nil

    menu, family, ctx = family_menu(sticky: true)
    menu.sticky_point.should be_nil # level 1 is never sticky
    menu.activate(menu.entry_for('>'))
    menu.set_selected(1)
    point = menu.sticky_point.not_nil!
    point.should eq({family, 1})
    # What Runner#run_space_verb does after the member ran: re-open, then resume.
    menu.open(Gori::Verb::Scope::Body, :request, ctx)
    menu.resume(point).should be_true
    menu.level.should eq(family)
    menu.selected.should eq(1)
    menu.selected_verb.try(&.id).should eq("demo.b")
  end

  # The Runner's half of stickiness, which no spec can reach through a tty-less Runner: the
  # card comes back only when the member opened nothing (the blocker snapshots match) and the
  # view in front is still the one the card describes.
  it "resumes a sticky card only over the same view with nothing opened" do
    was = Gori::Tui::ActionContext.new(Gori::Verb::Scope::Repeater, :request, subtabs: true)
    quiet = {:none, nil, false, false}
    SpaceMenu.resume_sticky?(quiet, quiet, was, was).should be_true
    # A member that opened a picker, an overlay or a field that takes the keys.
    SpaceMenu.resume_sticky?(quiet, {:none, nil, false, true}, was, was).should be_false
    SpaceMenu.resume_sticky?(quiet, {:columns, nil, false, false}, was, was).should be_false
    # A member that moved focus to another pane, tab or strip.
    SpaceMenu.resume_sticky?(quiet, quiet, was, Gori::Tui::ActionContext.new(Gori::Verb::Scope::Repeater, :response, subtabs: true)).should be_false
    SpaceMenu.resume_sticky?(quiet, quiet, was, Gori::Tui::ActionContext.new(Gori::Verb::Scope::Fuzzer, :request, subtabs: true)).should be_false
    SpaceMenu.resume_sticky?(quiet, quiet, was, Gori::Tui::ActionContext.new(Gori::Verb::Scope::Repeater, :request)).should be_false
    # The marks banner is state the card redraws, not a different view.
    SpaceMenu.resume_sticky?(quiet, quiet, was, Gori::Tui::ActionContext.new(Gori::Verb::Scope::Repeater, :request, subtabs: true, banner: "2 MARKED")).should be_true
  end
end

private def runner_code_for_menu : String
  File.read(File.join(__DIR__, "..", "..", "src", "gori", "tui", "runner.cr"))
    .lines.reject(&.lstrip.starts_with?('#')).join('\n')
end

# A resize that hides the Repeater's request column moves focus to TARGET (#1421) under an open
# card that still lists REQUEST's rows. `Runner.new` owns a terminal, so the wiring is pinned by
# reading the source (the idiom of spec/tui/modal_paste_guard_spec.cr).
describe "Runner — a space card whose pane moved under it" do
  it "closes the card when this frame's section is not the one it opened on" do
    src = runner_code_for_menu
    body = src[/private def close_space_menu_moved_under : Nil.*?^    end$/m]?.not_nil!
    body.should contain("was.section == focused_section")
    body.should contain("close_space_menu")
    prompts = src[/private def render_prompts\(.*?^    end$/m]?.not_nil!
    prompts.index!("close_space_menu_moved_under").should be < prompts.index!("@space_menu.render")
  end

  # A one-row card under a long section label drew its title as "SPACE · CO…".
  it "is never narrower than its own title" do
    ctx = FakeExecContext.new
    ctx.current_tab = :colormarker
    ctx.colormarker_rule_list_focused = false
    ctx.colormarker_colors_focused = true # the CUSTOM COLOURS pane, whose empty menu is one row
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Colormarker, :colors, ctx)
    menu.entries.should_not be_empty
    body = Rect.new(0, 0, 100, 30)
    backend = MemoryBackend.new(100, 30)
    menu.render(Screen.new(backend), body)
    top = backend.row(menu.box(body).y)
    top.should contain(" #{menu.card_title} ")
    top.should_not contain("…")
  end

  it "scrolls multi-column menus on short terminals instead of dropping trailing rows" do
    ctx = FakeExecContext.new
    ctx.selected = 5_i64
    menu = SpaceMenu.new(Gori::Verbs.registry)
    menu.open(Gori::Verb::Scope::Body, :common, ctx)
    last_title = menu.entries.last.title
    # Short multi-column viewport: avail = 10, fit = 2, History Body has >20 padded rows.
    body = Rect.new(0, 0, 80, 12)
    backend = MemoryBackend.new(80, 12)
    (menu.entries.size - 1).times { menu.move(1) }
    menu.render(Screen.new(backend), body)
    backend.contains?(last_title).should be_true
  end
end
