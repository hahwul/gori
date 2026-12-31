require "../spec_helper"
require "../support/memory_backend"
require "../support/fake_context"

include Gori::Tui

describe Gori::Tui::PaletteState do
  it "lists verbs, filters by query, and selects via the registry (P1)" do
    ctx = FakeExecContext.new
    palette = PaletteState.new(Gori::Verbs.registry)
    palette.reset(ctx)
    palette.results.size.should be > 0 # empty query lists everything available

    "quit".each_char { |c| palette.append(c, ctx) }
    palette.results.first.id.should eq("app.quit")
    palette.selected_verb.try(&.id).should eq("app.quit")
  end

  # The sandbox used to be reachable only from the Project NETWORK pane, so "is it Global?" is
  # the whole feature: a verb registered in any other scope compiles, wires up, passes its
  # verb_intents spec — and never appears here.
  it "surfaces the sandbox toggle for a 'sandbox' query (the palette lists Global verbs only)" do
    ctx = FakeExecContext.new
    palette = PaletteState.new(Gori::Verbs.registry)
    palette.reset(ctx)

    "sandbox".each_char { |c| palette.append(c, ctx) }
    palette.results.map(&.id).should contain("scope.toggle-sandbox")
    palette.selected_verb.try(&.id).should eq("scope.toggle-sandbox") # and it ranks first
  end

  # The keyset lives under "Settings: Key Behavior", a title no vim or helix user would type. The
  # section's keywords are what the search finds; a keyword match outranks an accidental
  # subsequence in another verb's title.
  it "finds the key settings by vim and helix" do
    ctx = FakeExecContext.new
    palette = PaletteState.new(Gori::Verbs.registry)
    {"vim", "helix", "Helix", "keyset"}.each do |q|
      palette.reset(ctx)
      q.each_char { |c| palette.append(c, ctx) }
      palette.selected_verb.try(&.id).should eq("settings.keys")
    end
  end

  it "keeps earlier settings names searchable" do
    ctx = FakeExecContext.new
    palette = PaletteState.new(Gori::Verbs.registry)
    {"hotkeys" => "settings.hotkeys", "keys" => "settings.keys", "change prefix" => "env.edit-prefix"}.each do |query, id|
      palette.reset(ctx)
      query.each_char { |c| palette.append(c, ctx) }
      palette.results.map(&.id).should contain(id), query
    end
  end

  # The global map is titled "Host overrides" like the Project sub-tab, CLI and MCP; its old
  # name "Hostnames" stays a keyword, so neither spelling loses the row.
  it "finds the global host overrides by its name and its old one" do
    ctx = FakeExecContext.new
    palette = PaletteState.new(Gori::Verbs.registry)
    {"host overrides", "hostnames", "hosts"}.each do |q|
      palette.reset(ctx)
      q.each_char { |c| palette.append(c, ctx) }
      palette.results.map(&.id).should contain("settings.host-overrides"), q
    end
  end

  # The job's own word, which the row does not spell.
  it "finds an action by the word for the job" do
    ctx = FakeExecContext.new
    palette = PaletteState.new(Gori::Verbs.registry)
    {"stop capture" => "capture.toggle", "approve" => "app.answer-agent", "identity" => "session.slot"}.each do |q, id|
      palette.reset(ctx)
      q.each_char { |c| palette.append(c, ctx) }
      palette.selected_verb.try(&.id).should eq(id), q
    end
    # The Repeater has no "Add issue" row; Link… opens the card that files one.
    %w[link.repeater.attach link.fuzzer.attach link.miner.attach].each do |id|
      Gori::Verb::Registry.strong?(Gori::Verbs.registry[id], "issue").should be_true
    end
  end

  # Someone arriving from Burp, ZAP or Caido types THEIR tool's word for the job. Every one of
  # these found nothing while the tab that does it sat one row away under another name.
  it "finds a tab by what other tools call it" do
    ctx = FakeExecContext.new
    palette = PaletteState.new(Gori::Verbs.registry)
    {"intruder" => "tab.fuzzer", "scanner" => "tab.probe", "collaborator" => "tab.oast",
     "param miner" => "tab.miner", "autorize" => "tab.authorize", "site map" => "tab.target",
     "match and replace" => "tab.rewriter", "crawler" => "tab.discover"}.each do |q, id|
      palette.reset(ctx)
      q.each_char { |c| palette.append(c, ctx) }
      palette.selected_verb.try(&.id).should eq(id)
    end
  end

  # A synonym begins like some gori name sooner or later ("intruder"/Intercept, "hidden"/
  # History). What a row SAYS has to win: a title word the query starts outranks a keyword.
  it "keeps a gori name ahead of another tab's synonym that starts the same way" do
    registry = Gori::Verbs.registry
    {"hi" => "tab.history", "int" => "tab.intercept", "inter" => "tab.intercept",
     "au" => "tab.authorize", "col" => "tab.colormarker", "rep" => "tab.repeater"}.each do |q, id|
      ranked = registry.rank(registry.select(&.id.starts_with?("tab.")), q)
      ranked.first.id.should eq(id), "#{q} → #{ranked.first.id}"
    end
  end

  it "finds a keyword only from its start, never as a scattered subsequence" do
    ctx = FakeExecContext.new
    palette = PaletteState.new(Gori::Verbs.registry)
    palette.reset(ctx)
    "hlx".each_char { |c| palette.append(c, ctx) }
    palette.results.map(&.id).should_not contain("settings.keys")
  end

  # A keyword hit lands at index 0, the best score there is, so it must not outrank the titles
  # that say the query: one letter never reaches the keywords, and a title that starts the
  # same way wins the tie.
  it "keeps short keyword hits under the titles that start with the query" do
    registry = Gori::Verbs.registry
    keys = registry["settings.keys"]
    Gori::Verb::Registry.score(keys, "o").should eq(Gori::Fuzzy.score("o", "#{keys.title} #{keys.id}".downcase))
    title_start = registry.find { |v| "#{v.title} #{v.id}".downcase.starts_with?("re") }.not_nil!
    hotkeys = registry["settings.hotkeys"]
    Gori::Verb::Registry.score(hotkeys, "re").not_nil!.should be < Gori::Verb::Registry.score(title_start, "re").not_nil!
  end

  it "does not split an emoji while editing the palette query" do
    ctx = FakeExecContext.new
    palette = PaletteState.new(Gori::Verbs.registry)
    palette.reset(ctx)
    "a👩‍💻b".each_char { |c| palette.append(c, ctx) }
    palette.edit(Termisu::Event::Key.new(Termisu::Input::Key::Left), ctx)
    palette.backspace(ctx)
    palette.query.should eq("ab")
  end

  it "moves the selection within results" do
    ctx = FakeExecContext.new
    palette = PaletteState.new(Gori::Verbs.registry)
    palette.reset(ctx)
    palette.move(1)
    palette.selected.should eq(1)
    palette.move(-5) # clamps
    palette.selected.should eq(0)
  end

  it "renders the overlay with the query and a result row" do
    ctx = FakeExecContext.new
    palette = PaletteState.new(Gori::Verbs.registry)
    palette.reset(ctx)
    "palette".each_char { |c| palette.append(c, ctx) }

    backend = MemoryBackend.new(80, 24)
    palette.render(Screen.new(backend), Rect.new(0, 0, 80, 24))
    backend.contains?("palette").should be_true         # the typed query
    backend.contains?("Command palette").should be_true # the matched verb title
  end

  it "keeps a result visible and clickable as the terminal shrinks to one result row" do
    ctx = FakeExecContext.new
    palette = PaletteState.new(Gori::Verbs.registry)
    palette.reset(ctx)
    "go to project".each_char { |c| palette.append(c, ctx) }

    {12, 11, 10}.each do |height|
      area = Layout.compute(40, height).body
      backend = MemoryBackend.new(40, height)
      box = palette.overlay_box(area)
      palette.render(Screen.new(backend), area)
      backend.row(box.y + 1).should contain("go to project")
      backend.row(box.y + 2).should contain("Go to Project")
      palette.row_at(box, box.x + 5, box.y + 2).should eq(palette.selected)
      palette.row_at(box, box.x + 5, box.bottom - 1).should be_nil
    end

    area = Layout.compute(40, 9).body
    backend = MemoryBackend.new(40, 9)
    palette.render(Screen.new(backend), area)
    palette.overlay_box(area).empty?.should be_true
    backend.contains?("esc to close").should be_true
    backend.contains?("Go to Project").should be_false
  end

  it "scrolls the visible window so a selection past the fold stays on-screen" do
    ctx = FakeExecContext.new
    palette = PaletteState.new(Gori::Verbs.registry)
    palette.reset(ctx)
    palette.results.size.should be > 12 # more verbs than fit the rendered list box

    last = palette.results.last.title

    # At the top the last result is below the fold → not rendered.
    top = MemoryBackend.new(80, 24)
    palette.render(Screen.new(top), Rect.new(0, 0, 80, 24))
    top.contains?(last).should be_false

    # Jump to the last result → the window scrolls to keep the selection visible.
    palette.move(palette.results.size) # clamps to the last index
    bottom = MemoryBackend.new(80, 24)
    palette.render(Screen.new(bottom), Rect.new(0, 0, 80, 24))
    bottom.contains?(last).should be_true
  end

  it "registers a Global 'Go to' jump for every catalog tab so each is palette-reachable" do
    r = Gori::Verbs.registry
    # The named tab jumps are the only by-command way to reach a tab hidden in
    # settings:tabs — so every entry in the canonical catalog (incl. the default-hidden
    # Miner) must have one, or it becomes unreachable from the palette.
    Gori::Tui::Chrome::TABS.each do |(tab, label)|
      verb = r["tab.#{tab}"]?
      verb.should_not be_nil
      verb.not_nil!.title.should eq("Go to #{label}")
      verb.not_nil!.scope.should eq(Gori::Verb::Scope::Global)
    end
  end

  it "surfaces the Fuzzer tab jump when the palette is filtered by 'fuzz'" do
    ctx = FakeExecContext.new
    palette = PaletteState.new(Gori::Verbs.registry)
    palette.reset(ctx)
    "fuzz".each_char { |c| palette.append(c, ctx) }
    palette.results.map(&.id).should contain("tab.fuzzer")
  end

  it "categorizes Global verbs so the palette can group them by kind" do
    r = Gori::Verbs.registry
    r["tab.history"].category.should eq(Gori::Verb::Category::Navigation)
    r["nav.next-tab"].category.should eq(Gori::Verb::Category::Navigation)
    r["app.back"].category.should eq(Gori::Verb::Category::Navigation)
    r["settings.theme"].category.should eq(Gori::Verb::Category::Settings)
    r["app.quit"].category.should eq(Gori::Verb::Category::System)
    r["app.palette"].category.should eq(Gori::Verb::Category::System)
    r["capture.toggle"].category.should eq(Gori::Verb::Category::Action) # the default kind
  end

  it "orders the empty-query palette: start → Go to → Settings → rest → Back → Quit" do
    ctx = FakeExecContext.new
    palette = PaletteState.new(Gori::Verbs.registry)
    palette.reset(ctx)
    ids = palette.results.map(&.id)

    # What the empty-state cards send a new operator here for leads the list.
    ids.first(3).should eq(%w[browser.open ca.export help.tour])
    ids[3].should start_with("tab.")

    # One Settings row, after the tab jumps; a section's row is not listed.
    settings = ids.select { |id| Gori::Verbs.registry[id].category.settings? }
    settings.should eq(["settings.open"])
    ids.index("settings.open").not_nil!.should be > ids.rindex(&.starts_with?("tab.")).not_nil!

    # Exit paths always finish the list
    ids[-2].should eq("app.back")
    ids[-1].should eq("app.quit")
  end

  it "still finds a Settings section the browse folds away, by typing" do
    ctx = FakeExecContext.new
    palette = PaletteState.new(Gori::Verbs.registry)
    palette.reset(ctx)
    "theme".each_char { |c| palette.append(c, ctx) }
    palette.results.map(&.id).should contain("settings.theme")
  end

  it "surfaces import commands when the palette is filtered by 'import:'" do
    ctx = FakeExecContext.new
    palette = PaletteState.new(Gori::Verbs.registry)
    palette.reset(ctx)
    "import:".each_char { |c| palette.append(c, ctx) }
    ids = palette.results.map(&.id)
    ids.should contain("import.har")
    ids.should contain("import.urls")
    ids.should contain("import.oas")
  end

  it "renders a verb's EFFECTIVE chord so a rebind is reflected (not the default)" do
    prev = Gori::Settings.keymap_overrides
    begin
      ctx = FakeExecContext.new
      palette = PaletteState.new(Gori::Verbs.registry)
      palette.reset(ctx)
      "Toggle capture".each_char { |c| palette.append(c, ctx) } # capture.toggle (default: c)

      # Default binding: the rebound label is nowhere on screen yet.
      Gori::Settings.keymap_overrides = {} of String => Array(String)
      base = MemoryBackend.new(80, 24)
      palette.render(Screen.new(base), Rect.new(0, 0, 80, 24))
      base.contains?("Ctrl+Y").should be_false

      # Rebind capture.toggle → ^Y; the palette's chord column must follow the keymap.
      Gori::Settings.keymap_overrides = {"capture.toggle" => ["ctrl-y"]}
      rebound = MemoryBackend.new(80, 24)
      palette.render(Screen.new(rebound), Rect.new(0, 0, 80, 24))
      rebound.contains?("Ctrl+Y").should be_true # written as every footer writes it (#1852)
      rebound.contains?("ctrl-y").should be_false
    ensure
      Gori::Settings.keymap_overrides = prev
    end
  end

  it "ignores a hand-edited override for a FIXED verb so it can't advertise a dead chord" do
    prev = Gori::Settings.keymap_overrides
    begin
      ctx = FakeExecContext.new
      palette = PaletteState.new(Gori::Verbs.registry)
      palette.reset(ctx)
      "Command palette".each_char { |c| palette.append(c, ctx) } # app.palette (FIXED: ^P hardcoded)

      # A hand-edited settings.json binds the FIXED app.palette to ctrl-y. Dispatch drops it
      # (rebindable? == false) and ^P still opens the palette — so the palette must NOT show it.
      Gori::Settings.keymap_overrides = {"app.palette" => ["ctrl-y"]}
      backend = MemoryBackend.new(80, 24)
      palette.render(Screen.new(backend), Rect.new(0, 0, 80, 24))
      backend.contains?("Ctrl+Y").should be_false # the dead override is filtered out
      backend.contains?("Ctrl+P").should be_true  # the real (default, hardcoded) chord shows
    ensure
      Gori::Settings.keymap_overrides = prev
    end
  end

  it "prints a colour-coded category sigil before each entry" do
    ctx = FakeExecContext.new
    palette = PaletteState.new(Gori::Verbs.registry)
    palette.reset(ctx)
    "Toggle capture".each_char { |c| palette.append(c, ctx) } # an Action verb

    backend = MemoryBackend.new(80, 24)
    palette.render(Screen.new(backend), Rect.new(0, 0, 80, 24))
    backend.contains?("▸ Toggle capture").should be_true # the Action sigil precedes the title
  end
end

# The palette's query has a caret now: `edit` takes the motions the `/` bars have.
describe Gori::Tui::PaletteState, "caret" do
  it "moves by word and inserts at the caret" do
    ctx = FakeExecContext.new
    palette = PaletteState.new(Gori::Verbs.registry)
    palette.reset(ctx)
    "quit now".each_char { |c| palette.append(c, ctx) }
    palette.edit(Termisu::Event::Key.new(Termisu::Input::Key::Left, Termisu::Input::Modifier::Ctrl), ctx).should be_true
    palette.append('x', ctx)
    palette.query.should eq("quit xnow")
    palette.edit(Termisu::Event::Key.new(Termisu::Input::Key::Home), ctx).should be_true
    palette.backspace(ctx) # at 0: nothing to delete, nothing raised
    palette.query.should eq("quit xnow")
    palette.edit(Termisu::Event::Key.new(Termisu::Input::Key::Delete), ctx).should be_true
    palette.query.should eq("uit xnow")
    palette.edit(Termisu::Event::Key.new(Termisu::Input::Key::LowerJ, Termisu::Input::Modifier::None, 'j'), ctx).should be_false
  end
end

# #1282: a TYPED query also searches the focused tab's actions, captured at ^P the way the
# space menu captures them at space (ActionContext). The empty browse stays Global.
describe Gori::Tui::PaletteState, "tab actions" do
  history_body = Gori::Tui::ActionContext.new(Gori::Verb::Scope::Body, :common)

  it "selects the full Open browser title across groups without moving the preview row" do
    {Gori::Verb::Scope::Body          => "history.open-browser",
     Gori::Verb::Scope::HistoryDetail => "detail.open-browser",
     Gori::Verb::Scope::Repeater      => "repeater.open-browser"}.each do |scope, preview|
      ctx = FakeExecContext.new
      ctx.selected = 5_i64
      ctx.current_tab = :repeater if scope == Gori::Verb::Scope::Repeater
      palette = PaletteState.new(Gori::Verbs.registry)
      palette.capture(ActionContext.new(scope, :common), ctx)
      ["Open Browser", "open  browser", " OPEN   BROWSER"].each do |query|
        palette.reset(ctx)
        query.each_char { |c| palette.append(c, ctx) }
        palette.query.should eq(query)
        palette.results.first.id.should eq(preview)
        palette.selected_verb.try(&.id).should eq("browser.open")
        palette.move(-1)
        palette.selected_verb.try(&.id).should eq(preview)
        palette.backspace(ctx)
        palette.selected_verb.try(&.id).should eq(preview)
      end
    end
  end

  it "keeps the tab first for identical Open browser titles" do
    ctx = FakeExecContext.new
    ctx.history_awaiting_traffic = true
    palette = PaletteState.new(Gori::Verbs.registry)
    palette.capture(history_body, ctx)
    palette.reset(ctx)
    "open browser".each_char { |c| palette.append(c, ctx) }
    palette.selected_verb.try(&.id).should eq("history.proxied-browser")
  end

  it "evaluates the focused scope once per capture and clears tab matches on an unscoped reopen" do
    registry = Gori::Verb::Registry.new
    ctx = FakeExecContext.new
    checked = [] of String
    enabled = true
    scope = Gori::Verb::Scope::Notes
    {"write" => :editor, "browse" => :list, "close" => :common, "rename" => :subtab}.each do |id, section|
      registry.register(Gori::Verb::Definition.new(id, "Note #{id}", "", scope, section: section,
        available: ->(_ctx : Gori::Verb::ExecContext) { checked << id; enabled }) { |_| nil })
    end
    palette = PaletteState.new(registry)
    here = ActionContext.new(scope, :editor, true)
    palette.capture(here, ctx)
    checked.should eq(%w[write browse close rename])
    enabled = false
    palette.reset(ctx)
    "note".each_char { |c| palette.append(c, ctx) }
    palette.results.map(&.id).sort!.should eq(%w[close rename write])
    checked.size.should eq(4)
    palette.capture(nil, ctx)
    palette.refresh(ctx)
    palette.results.should be_empty
    palette.capture(here, ctx)
    palette.refresh(ctx)
    checked.size.should eq(8)
    palette.results.should be_empty
  end

  it "finds a tab action from its own tab, and not from another tab" do
    ctx = FakeExecContext.new
    ctx.selected = 5_i64 # so History's flow-gated actions are available
    palette = PaletteState.new(Gori::Verbs.registry)
    palette.capture(history_body, ctx)
    palette.reset(ctx)
    "mock this".each_char { |c| palette.append(c, ctx) }
    palette.results.map(&.id).should contain("history.mock-response")

    palette.capture(Gori::Tui::ActionContext.new(Gori::Verb::Scope::Repeater, :request, true), ctx)
    palette.reset(ctx)
    "mock this".each_char { |c| palette.append(c, ctx) }
    palette.results.map(&.id).should_not contain("history.mock-response")
    palette.results.none?(&.id.starts_with?("history.")).should be_true
  end

  it "lists no tab actions without a captured context (Global only, as before)" do
    ctx = FakeExecContext.new
    ctx.selected = 5_i64
    palette = PaletteState.new(Gori::Verbs.registry)
    palette.reset(ctx)
    "mock this".each_char { |c| palette.append(c, ctx) }
    palette.results.map(&.id).should_not contain("history.mock-response")
    palette.tab_count.should eq(0)
  end

  it "does not list a tab action that is unavailable where ^P was pressed" do
    ctx = FakeExecContext.new
    reg = Gori::Verb::Registry.new
    reg.register(Gori::Verb::Definition.new("demo.on", "Zap on", "", Gori::Verb::Scope::Body) { |_| nil })
    reg.register(Gori::Verb::Definition.new("demo.off", "Zap off", "", Gori::Verb::Scope::Body,
      available: ->(_c : Gori::Verb::ExecContext) { false }) { |_| nil })
    palette = PaletteState.new(reg)
    palette.capture(history_body, ctx)
    palette.reset(ctx)
    "zap".each_char { |c| palette.append(c, ctx) }
    palette.results.map(&.id).should eq(["demo.on"])
  end

  it "keeps the empty-query browse exactly the curated Global list, rows and all" do
    ctx = FakeExecContext.new
    ctx.selected = 5_i64
    plain = PaletteState.new(Gori::Verbs.registry)
    plain.reset(ctx)
    scoped = PaletteState.new(Gori::Verbs.registry)
    scoped.capture(Gori::Tui::ActionContext.new(Gori::Verb::Scope::Body, :common, banner: "3 MARKED"), ctx)
    scoped.reset(ctx)

    scoped.results.map(&.id).should eq(plain.results.map(&.id))
    scoped.tab_count.should eq(0)
    a = MemoryBackend.new(80, 24)
    b = MemoryBackend.new(80, 24)
    plain.render(Screen.new(a), Rect.new(0, 0, 80, 24))
    scoped.render(Screen.new(b), Rect.new(0, 0, 80, 24))
    24.times do |y|
      # The query line is the one difference: its placeholder promises the tab search.
      next b.row(y).should(contain("Search this tab")) if a.row(y).includes?("›")
      b.row(y).should eq(a.row(y))
      80.times { |x| b.fg_at(x, y).should eq(a.fg_at(x, y)) }
    end
  end

  # The browse is app commands only; the empty query line says the search reaches the tab.
  it "tells an empty query line that typing also searches the tab's actions" do
    ctx = FakeExecContext.new
    reg = Gori::Verb::Registry.new
    reg.register(Gori::Verb::Definition.new("demo.global", "Zap", "", Gori::Verb::Scope::Global) { |_| nil })
    reg.register(Gori::Verb::Definition.new("demo.tail", "Zip all", "", Gori::Verb::Scope::Body, menu: :palette) { |_| nil })
    palette = PaletteState.new(reg)
    palette.capture(history_body, ctx)
    palette.reset(ctx)
    palette.results.map(&.id).should eq(["demo.global"]) # the browse itself is unchanged
    backend = MemoryBackend.new(80, 24)
    palette.render(Screen.new(backend), Rect.new(0, 0, 80, 24))
    backend.contains?("Search this tab (1) + app").should be_true

    "zi".each_char { |c| palette.append(c, ctx) }
    typed = MemoryBackend.new(80, 24)
    palette.render(Screen.new(typed), Rect.new(0, 0, 80, 24))
    typed.contains?("Search this tab").should be_false

    PaletteState.new(reg).search_hint.should be_nil # no captured tab, nothing to promise
  end

  it "searches the title captured at open and keeps the original name on the same row" do
    ctx = FakeExecContext.new
    reg = Gori::Verb::Registry.new
    reg.register(Gori::Verb::Definition.new("demo.copy", "Copy line", "", Gori::Verb::Scope::Body) { |_| nil })
    reg.register(Gori::Verb::Definition.new("demo.global", "Selection", "", Gori::Verb::Scope::Global) { |_| nil })
    ctx.menu_titles["demo.copy"] = "Copy selection"
    palette = PaletteState.new(reg)
    palette.capture(history_body, ctx)
    ctx.menu_titles.clear
    ["Selection", "Copy selection ", "Copy line", "copy"].each do |query|
      palette.reset(ctx)
      query.each_char { |c| palette.append(c, ctx) }
      palette.tab_count.should eq(1)
      palette.selected_verb.should eq(reg["demo.copy"])
      b = MemoryBackend.new(40, 8)
      palette.render(Screen.new(b), Rect.new(0, 0, 40, 8))
      b.contains?("Copy selection").should be_true
    end

    palette.capture(history_body, ctx)
    palette.reset(ctx)
    "selection".each_char { |c| palette.append(c, ctx) }
    palette.results.map(&.id).should eq(["demo.global"])
  end

  it "shows the focused pane at 40 columns and keeps Quick List in its original scope" do
    ctx = FakeExecContext.new
    ctx.current_tab = :fuzzer
    reg = Gori::Verbs.registry
    palette = PaletteState.new(reg)
    [:template, :config].each do |pane|
      ctx.focused_section = pane
      here = ActionContext.capture(reg, detail: false, focus: :body, scope: Gori::Verb::Scope::Fuzzer, pane_section: pane)
      palette.capture(here, ctx)
      palette.reset(ctx)
      b = MemoryBackend.new(40, 8)
      palette.render(Screen.new(b), Rect.new(0, 0, 40, 8))
      b.contains?("Search #{pane.to_s.upcase} (").should be_true
      b.contains?(") + app").should be_true

      ["Quick List", "Add List payload set"].each do |query|
        palette.reset(ctx)
        query.each_char { |c| palette.append(c, ctx) }
        if pane == :template
          palette.selected_verb.try(&.id).should eq("fuzz.list-paste")
        else
          palette.results.should be_empty
          empty = MemoryBackend.new(40, 8)
          palette.render(Screen.new(empty), Rect.new(0, 0, 40, 8))
          empty.contains?("Try TEMPLATE").should be_true
        end
      end
    end
  end

  it "selects the catch toggle from Intercept even when other rows contain 'on' inside a word" do
    ctx = FakeExecContext.new
    ctx.current_tab = :intercept
    palette = PaletteState.new(Gori::Verbs.registry)
    palette.capture(ActionContext.new(Gori::Verb::Scope::Intercept, :common), ctx)
    {"Catch on" => "intercept.toggle", "Catch off" => "intercept.toggle", "Catch on/off" => "intercept.toggle",
     "Catch direction" => "intercept.direction", "Catch condition" => "intercept.filter"}.each do |query, id|
      palette.reset(ctx)
      query.each_char { |c| palette.append(c, ctx) }
      palette.selected_verb.try(&.id).should eq(id), "#{query} → #{palette.results.map(&.id)}"
    end
  end

  it "matches the whole count in a marked title, including a separated query" do
    ctx = FakeExecContext.new
    ctx.selected = 1_i64
    ctx.menu_titles["history.delete"] = "Delete 13 flows"
    palette = PaletteState.new(Gori::Verbs.registry)
    palette.capture(ActionContext.new(Gori::Verb::Scope::Body, :common, banner: "13 MARKED"), ctx)
    ["delete 3 flows", "delete 1", "3 flows", "delete 1 3 flows"].each do |query|
      palette.reset(ctx)
      query.each_char { |c| palette.append(c, ctx) }
      palette.results.map(&.id).should_not contain("history.delete"), query
    end
    ["delete flow", "delete flows", "delete 13 flows", "13 flows"].each do |query|
      palette.reset(ctx)
      query.each_char { |c| palette.append(c, ctx) }
      palette.results.map(&.id).should contain("history.delete"), query
    end
  end

  it "ranks tab matches ahead of Global ones, under a THIS TAB header" do
    ctx = FakeExecContext.new
    reg = Gori::Verb::Registry.new
    # The Global title is the exact query, so it would win any single ranking (the tab row says
    # it too, later: a row that only scattered it would drop out — `Registry.strong?`).
    reg.register(Gori::Verb::Definition.new("demo.global", "zap", "", Gori::Verb::Scope::Global) { |_| nil })
    reg.register(Gori::Verb::Definition.new("demo.tab", "Pan and zap", "", Gori::Verb::Scope::Body) { |_| nil })
    palette = PaletteState.new(reg)
    palette.capture(history_body, ctx)
    palette.reset(ctx)
    "zap".each_char { |c| palette.append(c, ctx) }
    palette.results.map(&.id).should eq(["demo.tab", "demo.global"])
    palette.tab_count.should eq(1)
    palette.selected_verb.try(&.id).should eq("demo.tab")

    backend = MemoryBackend.new(80, 24)
    palette.render(Screen.new(backend), Rect.new(0, 0, 80, 24))
    rows = (0...24).map { |y| backend.row(y) }
    tab_header = rows.index(&.includes?("THIS TAB")).not_nil!
    tab_row = rows.index(&.includes?("Pan and zap")).not_nil!
    app_header = rows.index(&.includes?("─ APP ─")).not_nil!
    tab_header.should be < tab_row
    tab_row.should be < app_header

    # A click on a header selects nothing; a click on the Global row picks it.
    box = palette.overlay_box(Rect.new(0, 0, 80, 24))
    palette.row_at(box, box.x + 5, tab_header).should be_nil
    palette.row_at(box, box.x + 5, app_header + 1).should eq(1)

    # A narrow body still has room for a result, but not for a full header.
    narrow = Rect.new(0, 0, 14, 12)
    small = MemoryBackend.new(20, 12)
    palette.render(Screen.new(small), narrow)
    box = palette.overlay_box(narrow)
    small.grid[box.y + 3][box.right - 1].should eq('│')
    small.row(box.y + 3)[box.right..].strip.should be_empty

    # The group header yields to the selected command when there is one row.
    short = Rect.new(0, 0, 40, 4)
    compact = MemoryBackend.new(40, 4)
    palette.render(Screen.new(compact), short)
    box = palette.overlay_box(short)
    compact.row(2).should contain("Pan and zap")
    palette.row_at(box, box.x + 5, box.y + 2).should eq(0)
  end

  it "ranks a real tab action ahead of the Global jump that shares its words" do
    ctx = FakeExecContext.new
    ctx.selected = 5_i64
    palette = PaletteState.new(Gori::Verbs.registry)
    palette.capture(history_body, ctx)
    palette.reset(ctx)
    "repeater".each_char { |c| palette.append(c, ctx) }
    ids = palette.results.map(&.id)
    ids.first.should eq("history.repeater")
    ids.index("history.repeater").not_nil!.should be < ids.index("tab.repeater").not_nil!
  end

  it "shows the marks banner in the title while tab rows are listed" do
    ctx = FakeExecContext.new
    ctx.selected = 5_i64
    palette = PaletteState.new(Gori::Verbs.registry)
    palette.capture(Gori::Tui::ActionContext.new(Gori::Verb::Scope::Body, :common, banner: "3 MARKED"), ctx)
    palette.reset(ctx)
    palette.title.should eq("COMMANDS") # the browse has no tab rows for it to speak for
    "delete flow".each_char { |c| palette.append(c, ctx) }
    palette.title.should eq("COMMANDS · 3 MARKED")
    backend = MemoryBackend.new(80, 24)
    palette.render(Screen.new(backend), Rect.new(0, 0, 80, 24))
    backend.contains?("COMMANDS · 3 MARKED").should be_true
  end

  it "hints a tab row's chord, else its space-menu letter" do
    ctx = FakeExecContext.new
    reg = Gori::Verb::Registry.new
    reg.register(Gori::Verb::Definition.new("demo.chorded", "Zap chorded", "", Gori::Verb::Scope::Body,
      [Gori::Verb::Chord.new("r", ctrl: true)]) { |_| nil })
    reg.register(Gori::Verb::Definition.new("demo.lettered", "Zap lettered", "", Gori::Verb::Scope::Body,
      mnemonic: 'Q') { |_| nil })
    reg.register(Gori::Verb::Definition.new("demo.bare", "Zap bare", "", Gori::Verb::Scope::Body) { |_| nil })
    palette = PaletteState.new(reg)
    palette.capture(history_body, ctx)
    palette.reset(ctx)
    "zap".each_char { |c| palette.append(c, ctx) }
    palette.tab_count.should eq(3) # no menu_key is no bar: search finds a keyless action too

    backend = MemoryBackend.new(80, 24)
    palette.render(Screen.new(backend), Rect.new(0, 0, 80, 24))
    rows = (0...24).map { |y| backend.row(y) }
    rows.find(&.includes?("Zap chorded")).not_nil!.should contain("Ctrl+R")
    rows.find(&.includes?("Zap lettered")).not_nil!.should contain("Space → Q")
    rows.find(&.includes?("Zap bare")).not_nil!.should_not contain("Space →")
  end

  # A family member has no level-1 letter (#1274 WP9), yet search still finds it by title, and
  # its row names the two keys that reach it.
  it "finds a family member by title and hints its two-key menu path" do
    ctx = FakeExecContext.new
    reg = Gori::Verb::Registry.new
    reg.register_family(Gori::Verb::Family.new(:send, "Send to…", '>', :send, [{:to_zap, 'z'}]))
    reg.register(Gori::Verb::Definition.new("demo.member", "Zap member", "", Gori::Verb::Scope::Body,
      intent: :to_zap) { |_| nil })
    palette = PaletteState.new(reg)
    palette.capture(history_body, ctx)
    palette.reset(ctx)
    "zap".each_char { |c| palette.append(c, ctx) }
    palette.results.map(&.id).should eq(["demo.member"])

    backend = MemoryBackend.new(80, 24)
    palette.render(Screen.new(backend), Rect.new(0, 0, 80, 24))
    (0...24).map { |y| backend.row(y) }.find(&.includes?("Zap member")).not_nil!.should contain("Space → > → z")
  end

  # Opening ^P over an open History detail: the detail's actions are what search finds, and
  # closing the palette puts the detail back so the pick runs against the flow on screen.
  it "searches an open History detail's actions and returns to the detail on close" do
    ctx = FakeExecContext.new
    here = Gori::Tui::ActionContext.capture(Gori::Verbs.registry, detail: true, focus: :body,
      scope: Gori::Verb::Scope::Body, pane_section: :common)
    here.scope.should eq(Gori::Verb::Scope::HistoryDetail)
    palette = PaletteState.new(Gori::Verbs.registry)
    palette.capture(here, ctx)
    palette.reset(ctx)
    "mine param".each_char { |c| palette.append(c, ctx) }
    palette.selected_verb.try(&.id).should eq("detail.mine")
    palette.tab_verb?(Gori::Verbs.registry["detail.mine"]).should be_true
    palette.tab_verb?(Gori::Verbs.registry["app.quit"]).should be_false

    Runner.palette_return(OverlayKind::Detail).should eq(OverlayKind::Detail)
    Runner.palette_return(OverlayKind::None).should eq(OverlayKind::None)
    Runner.palette_return(OverlayKind::Confirm).should eq(OverlayKind::None)
  end

  # ^P over the History drill-in drew the bare list behind the palette: the palette takes
  # the `@overlay` slot the drill-in holds, and History drew on `overlay == :detail`. The same
  # went for every card opened over the flow. What History draws on now, and what a card
  # opened over it inherits.
  it "keeps the History drill-in beneath the palette and the cards over it" do
    none = OverlayKind::None
    Runner.detail_beneath?(OverlayKind::Detail, none, nil).should be_true
    Runner.detail_beneath?(none, none, nil).should be_false

    Runner.detail_beneath?(OverlayKind::Palette, OverlayKind::Detail, nil).should be_true
    Runner.detail_beneath?(OverlayKind::Palette, none, nil).should be_false

    card = ConfirmDialog.new("DELETE", "delete it?")
    Runner.detail_beneath?(card.key, none, card).should be_false
    card.over_detail = true # stamped by open_overlay over the drill-in; a nested card inherits it
    Runner.detail_beneath?(card.key, none, card).should be_true
    Runner.detail_beneath?(card.key, none, nil).should be_false # a reset @overlay leaves no card
  end
end

# Two evaluators coming from Burp and Caido typed their own words into ^P on History and got
# Clear history for `cert`, Mock this response for `theme`, and nothing at all for `proxy`.
describe Gori::Tui::PaletteState, "what a newcomer types" do
  history_body = Gori::Tui::ActionContext.new(Gori::Verb::Scope::Body, :common)

  typed = ->(q : String) do
    ctx = FakeExecContext.new
    ctx.selected = 5_i64 # History's flow actions are listed, as on the seeded project
    palette = PaletteState.new(Gori::Verbs.registry)
    palette.capture(history_body, ctx)
    palette.reset(ctx)
    q.each_char { |c| palette.append(c, ctx) }
    palette
  end

  it "finds Toggle intercept by the Catch labels in Help and the empty state" do
    ["Catch on/off", "Catch on", "Catch off", "Toggle intercept"].each do |query|
      typed.call(query).selected_verb.try(&.id).should eq("intercept.toggle")
    end
  end

  it "lands each word within the first three rows" do
    {
      "proxy" => "settings.network", "port" => "settings.network",
      "bind" => "settings.network", "listen" => "settings.network",
      "upstream" => "settings.network", "proxy port" => "settings.network",
      "sitemap" => "tab.target", "copy as curl" => "history.copy-as",
      "curl" => "history.copy-as", "diff" => "tab.comparer",
      "compare" => "tab.comparer", "decode base64" => "tab.decoder",
      "base64" => "tab.decoder", "websocket" => "tab.history",
      "dark mode" => "settings.theme", "find" => "history.query",
      "search" => "history.query", "new issue" => "issue.create",
      "save" => "issues.export", "export" => "issues.export",
      "har" => "import.har", "scope" => "scope.add-host",
      "int" => "tab.intercept", "intruder" => "tab.fuzzer",
      "match and replace" => "tab.rewriter", "replay" => "tab.repeater",
    }.each do |q, id|
      top = typed.call(q).results.first(3).map(&.id)
      top.should contain(id), "#{q.inspect} → #{top}"
    end
  end

  it "opens on the row that says the query, not one that scatters it" do
    {"cert" => "ca.export", "theme" => "settings.theme", "back to live" => "history.back-to-live"}.each do |q, id|
      palette = typed.call(q)
      palette.selected_verb.try(&.id).should eq(id), "#{q} → #{palette.results.first(3).map(&.id)}"
      palette.results.map(&.id).should_not contain("history.clear") # c…e…r…t
    end
    typed.call("theme").tab_count.should eq(0) # no THIS TAB row says it, so none is listed
    # The space on the way to a second word is still the same query.
    typed.call("cert ").results.map(&.id).sort!.should eq(typed.call("cert").results.map(&.id).sort!)
  end

  # Nothing better exists, so an abbreviation keeps its scattered finds — but the cursor does
  # not start on a wipe.
  it "keeps scattered finds when no row says the query, off a destructive row" do
    typed.call("stp").selected_verb.try(&.id).should eq("history.repeater") # S…end T…o rePeater
    clr = typed.call("clr")
    clr.results.first.id.should eq("history.clear") # still found, and still first
    clr.selected_verb.not_nil!.group.should_not eq(:wipe)
  end

  it "leaves a one-letter query exactly as it ranked before" do
    reg = Gori::Verbs.registry
    ctx = FakeExecContext.new
    ctx.selected = 5_i64
    %w[a c x r].each do |q|
      expected = reg.rank(reg.for_view(Gori::Verb::Scope::Body, :common, ctx), q) +
                 reg.for_scope(Gori::Verb::Scope::Global, ctx, q)
      typed.call(q).results.map(&.id).should eq(expected.map(&.id))
    end
  end
end

# Someone arriving from Burp Suite or Caido types THEIR tool's word. Each row is (query → the
# row ^P opens on). `history_body` is ^P from the History list with a flow under the cursor
# (and marked, so Link… is offered); nil is ^P where the focused tab adds nothing.
describe Gori::Tui::PaletteState, "Burp and Caido words" do
  history_body = Gori::Tui::ActionContext.new(Gori::Verb::Scope::Body, :common)

  top = ->(here : Gori::Tui::ActionContext?, q : String, marked : Bool) do
    ctx = FakeExecContext.new
    ctx.selected = 5_i64
    ctx.marks = [5_i64] if marked
    palette = PaletteState.new(Gori::Verbs.registry)
    palette.capture(here, ctx)
    palette.reset(ctx)
    q.each_char { |c| palette.append(c, ctx) }
    palette.results.first?.try(&.id)
  end

  it "opens on the gori row for the other tool's word" do
    {
      # Burp
      "intruder" => "tab.fuzzer", "turbo intruder" => "tab.fuzzer", "scanner" => "tab.probe",
      "live scan" => "tab.probe", "passive scan" => "tab.probe", "collaborator" => "tab.oast",
      "proxy history" => "tab.history", "logger" => "tab.history", "site map" => "tab.target",
      "match and replace" => "tab.rewriter", "param miner" => "tab.miner", "guess params" => "tab.miner",
      "autorize" => "tab.authorize", "organizer" => "tab.notes", "highlight" => "tab.colormarker",
      "session handling" => "session.slot", "macro" => "session.slot", "burp browser" => "browser.open",
      "preferences" => "settings.open", "user options" => "settings.open", "options" => "settings.open",
      "socks" => "settings.network", "upstream proxy" => "settings.network", "report" => "issues.export",
      # Caido
      "http history" => "tab.history", "replay" => "tab.repeater", "automate" => "tab.fuzzer",
      "tamper" => "tab.rewriter", "convert" => "tab.decoder", "findings" => "tab.issues",
      "environment" => "settings.env", "backups" => "app.back", "archive" => "app.back",
      "assistant" => "app.tell-agent", "save" => "issues.export",
    }.each do |q, id|
      top.call(nil, q, false).should eq(id), q
    end
  end

  it "opens on the History action for the other tool's verb" do
    {
      "send to intruder" => "history.fuzz", "send to automate" => "history.fuzz",
      "send to replay" => "history.repeater", "replay" => "history.repeater",
      "send to autorize" => "history.authorize", "copy as curl command" => "history.copy-as",
      "csrf" => "history.copy-as", "httpql" => "history.query", "search" => "history.query",
      "filter presets" => "history.view", "comment" => "link.history.attach",
      "report" => "issues.export",
    }.each do |q, id|
      top.call(history_body, q, true).should eq(id), q
    end
  end

  # The request transforms are palette-only, so these words are the only way to them.
  it "finds the Repeater's request transforms by the other tool's words" do
    repeater_request = Gori::Tui::ActionContext.new(Gori::Verb::Scope::Repeater, :request, true)
    found = ->(q : String) do
      ctx = FakeExecContext.new
      ctx.current_tab = :repeater
      palette = PaletteState.new(Gori::Verbs.registry)
      palette.capture(repeater_request, ctx)
      palette.reset(ctx)
      q.each_char { |c| palette.append(c, ctx) }
      palette.results.map(&.id)
    end
    found.call("change request method").first.should eq("repeater.change-method")
    %w[repeater.body-to-json repeater.body-to-form repeater.body-to-multipart repeater.body-to-xml].each do |id|
      found.call("change body encoding").should contain(id)
      found.call("content type converter").should contain(id)
      found.call("convert").should contain(id)
    end
    found.call("convert").should contain("repeater.change-method")
    found.call("convert body to xml").first.should eq("repeater.body-to-xml")
    ["field list", "h2 fields", "hpack", "smuggling", "desync", "crlf", "pseudo-header"].each do |q|
      found.call(q).should contain("repeater.field-list"), q
    end
  end

  # The synonyms must not take gori's own names: each short prefix opens where it did before
  # they were added, from both contexts.
  it "leaves gori's own names and their prefixes where they were" do
    {
      "hi" => "tab.history", "his" => "tab.history", "hist" => "tab.history",
      "int" => "intercept.toggle", "inter" => "intercept.toggle", "fu" => "tab.fuzzer",
      "fuzz" => "tab.fuzzer", "rep" => "rules.edit", "repe" => "tab.repeater", "dec" => "tab.decoder",
      "pro" => "app.back", "prob" => "tab.probe", "proj" => "app.back", "sett" => "settings.open",
      "tar" => "tab.target", "min" => "tab.miner", "oa" => "tab.oast", "seq" => "tab.sequencer",
      "col" => "tab.colormarker", "rew" => "tab.rewriter", "iss" => "tab.issues",
      "au" => "tab.authorize", "auth" => "tab.authorize", "ev" => "tab.evidence", "jw" => "tab.jwt",
      "coo" => "tab.cookie", "he" => "tab.help", "cap" => "capture.toggle", "br" => "browser.open",
      "exp" => "issues.export", "gu" => "help.tour", "gen" => "settings.general",
    }.each do |q, id|
      top.call(nil, q, false).should eq(id), q
    end
    {
      "hi" => "history.clear", "int" => "intercept.toggle", "inter" => "intercept.toggle",
      "fuzz" => "history.fuzz", "rep" => "history.repeater", "dec" => "tab.decoder",
      "pro" => "history.probe-active", "sett" => "settings.open", "tar" => "tab.target",
      "min" => "history.mine", "seq" => "history.sequence", "comp" => "history.compare",
      "col" => "history.columns", "rew" => "tab.rewriter", "iss" => "issue.create",
      "auth" => "history.authorize", "dis" => "history.discover", "hel" => "tab.help",
      "sco" => "scope.add-host", "bro" => "history.open-browser", "gu" => "help.tour",
      "gen" => "settings.general",
    }.each do |q, id|
      top.call(history_body, q, false).should eq(id), q
    end
  end
end

describe "Navigation help on a palette miss" do
  it "names the other pane without making its action executable" do
    ctx = FakeExecContext.new
    reg = Gori::Verb::Registry.new
    reg.register(Gori::Verb::Definition.new("demo.spelling", "Check spelling", "",
      Gori::Verb::Scope::Notes, section: :editor) { |_| nil })
    state = PaletteState.new(reg)
    state.capture(ActionContext.new(Gori::Verb::Scope::Notes, :subtab), ctx)
    state.reset(ctx)
    "spelling".each_char { |c| state.append(c, ctx) }
    be = MemoryBackend.new(60, 12)
    state.render(Screen.new(be), Rect.new(0, 0, 60, 12))
    be.contains?("Try EDITOR").should be_true
    be.contains?("Check spelling").should be_true
    state.selected_verb.should be_nil
    state.results.should be_empty
  end
end

describe Gori::Tui::PaletteState::Sample do
  it "uses the curated browse and searches the remaining examples by keyword" do
    registry = Gori::Verbs.registry
    sample = Tutorial.palette_sample(registry)
    palette = PaletteState.new(registry)
    palette.reset(sample)
    palette.results.first(3).map(&.id).should eq(Gori::Verb::Registry::PALETTE_START)
    palette.results.map(&.id).should_not contain("settings.theme")
    palette.tab_count.should eq(0)
    "dark mode".each_char { |ch| palette.append(ch, sample) }
    palette.selected_verb.try(&.id).should eq("settings.theme")
  end
end

describe Gori::Tui::PaletteState do
  it "clears the previous selection on the next command palette frame" do
    palette = PaletteState.new(Gori::Verbs.registry)
    palette.reset(FakeExecContext.new)
    area = Rect.new(0, 0, 96, 28)
    a, b = MemoryBackend.new(96, 28), MemoryBackend.new(96, 28)
    screen = Screen.new(a)
    palette.render(screen, area)
    palette.move(1)
    palette.render(screen, area)
    palette.render(Screen.new(b), area)
    a.cluster_grid.should eq(b.cluster_grid)
    a.fg_grid.should eq(b.fg_grid)
    a.bg_grid.should eq(b.bg_grid)
  end
end
