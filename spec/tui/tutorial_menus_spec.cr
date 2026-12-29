require "../spec_helper"
require "../support/memory_backend"
require "../support/scripted_terminal"

private alias Tour = Gori::Tui::Tutorial

# The tour's mock space menu and palette rows are real verbs, read from the registry, so the
# letters and keys a new user learns there are the ones the app answers (#1274, #1282). These
# pin that they stay real: a verb renamed away, a row that lost its letter, or a family that
# moved its key would otherwise leave the tour teaching a key that does nothing.
describe "Gori::Tui::Tutorial mock menus" do
  registry = Gori::Verbs.registry

  it "letters every level-1 row from the registry, and adds the Send flow to… row" do
    rows = Tour.space_rows(registry)
    rows.size.should eq(Tour::SPACE_VERBS.size + 1)
    Tour::SPACE_VERBS.each do |id|
      verb = registry[id]
      row = rows.find! { |r| r.title == verb.title }
      [row.key].should eq(registry.menu_keys(id))
      row.opens.should be_false
    end
    fam = rows.find!(&.opens)
    fam.key.should eq(Gori::Verbs::SEND_FLOW.key)
    fam.title.should eq(Gori::Verbs::SEND_FLOW.title)
  end

  # The real card drops a chord hint equal to the row's own letter (`SpaceMenu#chord_hint`);
  # the mock printed `y Copy flow y` (#1382).
  it "never repeats a row's letter as its chord hint, as the real card does" do
    (Tour.space_rows(registry) + Tour.send_rows(registry)).each do |row|
      next if row.opens
      row.hint.should_not eq(row.key.to_s)
      row.hint.should_not eq(row.key.to_s.upcase)
    end
    copy = Tour.space_rows(registry).find! { |r| r.title == registry["history.copy"].title }
    copy.hint.should eq("")
  end

  it "letters the second card from the family table" do
    rows = Tour.send_rows(registry)
    rows.size.should eq(Tour::SEND_VERBS.size)
    Tour::SEND_VERBS.zip(rows).each do |(id, row)|
      row.key.should eq(registry.l2_key(registry[id]))
    end
  end

  it "keeps the family row on screen at the smallest card" do
    # Leave the tab bar, the pane floor and both menu borders visible.
    (Tour::SEND_ROW_AT + 1).should be <= Tour::SHELL_ROWS - 2 - 2
  end

  it "stands the menu and palette lessons on the History chip" do
    Tour::TABS[Tour::HISTORY_TAB].should eq("History")
  end

  it "only jumps to numbered tabs in the mock" do
    Tour::PALETTE_TABS.each do |id, idx|
      registry[id].title.should eq("Go to #{Tour::TABS[idx]}")
    end
  end
end

describe "Gori::Tui::Tutorial step order" do
  it "teaches the menu before the palette, whose hints spell menu paths" do
    Tour::Step::SpaceMenu.value.should be < Tour::Step::Palette.value
    Tour::STEP_RAIL.map { |(_, step)| step }.should eq(Tour::Step.values)
  end
end

describe "Gori::Tui::Tutorial mock sub-tab strips" do
  # The strip the Navigate lesson walks through is the app's, not a lookalike: Project and
  # Target have one, History (where the menu and palette lessons stand) does not.
  it "reads Project's and Target's chips from their real sets" do
    Tour.strip_labels(0).should eq(Gori::Tui::ProjectView::PANE_LABELS)
    Tour.strip_labels(1).should eq(Gori::Tui::TargetController::SUBS)
    Tour.strip_labels(Tour::HISTORY_TAB).should be_nil
  end

  it "names each focus level the way the app's badge does" do
    Tour.focus_badge(:menu).should eq("TABS")
    Tour.focus_badge(:strip).should eq("SUBTABS")
    Tour.focus_badge(:body).should eq("BODY")
    Tour.focus_badge(:body, insert: true).should eq("INS")
    # The badge's reservation fits its widest word, so the chips never shift under it.
    Tour.focus_badge(:body, pane: 1).should eq("READ")
    [:menu, :strip, :body, :space, :palette].each do |lvl|
      (Tour.focus_badge(lvl, true).size + 2).should be <= Tour::BADGE_W
    end
  end
end

# Forward and drop decide the selected (top) request, so the mock queue must shrink from the
# top: drawn as a count from the first row, `f` on /api/users made /admin vanish.
describe "Gori::Tui::Tutorial intercept mock" do
  it "drops the forwarded request, not the one below it" do
    Tour.held_rows(2).map { |(_, path, _)| path }.should eq(["/api/users", "/admin"])
    Tour.held_rows(1).map { |(_, path, _)| path }.should eq(["/admin"])
    Tour.held_rows(0).should be_empty
  end
end

private alias TourKey = Termisu::Input::Key

# Drive the tutorial's own event and rendering paths, including the minimum
# supported terminal. A key must never open a card only the input handler sees.
private class InteractiveTour < Gori::Tui::Tutorial
  getter screen : MemoryBackend

  def initialize(step : Step, width = 80, height = 24)
    super(ScriptedTerminal.allocate)
    @screen = MemoryBackend.new(width, height)
    @backend = @screen
    jump_to(step)
    render
  end

  def press(key : TourKey, mod = Termisu::Input::Modifier::None, char : Char? = nil) : Nil
    handle_event(Termisu::Event::Key.new(key, mod, char))
    render
  end

  def type(text : String) : Nil
    text.each_char { |ch| press(TourKey.from_char(ch), char: ch) }
  end

  def palette : Nil
    press(TourKey::LowerP, Termisu::Input::Modifier::Ctrl)
  end

  def click(label : String) : Nil
    y = @screen.grid.index!(&.join.includes?(label))
    x = @screen.row(y).index!(label)
    handle_event(Termisu::Event::Mouse.new(x + 1, y + 1, Termisu::Event::Mouse::Button::Left))
    render
  end

  def preview(tick : Int32) : Nil
    @tick = tick
    render
  end

  def selection : String?
    @palette.selected_verb.try(&.id)
  end

  def completed? : Bool
    step_completed?(@step)
  end
end

describe "interactive tutorial" do
  it "shows both overlays in Navigate and restores the same focus after Esc" do
    tour = InteractiveTour.new(Tour::Step::Navigate, 40, 16)
    tour.type("2")
    tour.press(TourKey::Down)
    tour.press(TourKey::Space)
    tour.screen.contains?("SPACE").should be_true
    tour.screen.contains?("2:Target").should be_true
    tour.screen.contains?("esc close").should be_true
    tour.press(TourKey::Escape)
    tour.palette
    tour.screen.contains?("COMMANDS").should be_true
    tour.screen.contains?("PALETTE").should be_true
    tour.press(TourKey::Escape)
    tour.screen.contains?("SUBTABS").should be_true
  end

  it "keeps the displayed tab when a click takes over its demo strip" do
    tour = InteractiveTour.new(Tour::Step::Navigate)
    tour.preview(24)
    tour.click("Discover")
    tour.screen.contains?("SUBTABS ").should be_true
    tour.screen.contains?("Discover").should be_true
    tour.screen.contains?("· demo").should be_false
    tour.press(TourKey::Down)
    tour.screen.contains?(" BODY ").should be_true
  end

  it "moves through the Space menu without advancing lessons or wrapping" do
    tour = InteractiveTour.new(Tour::Step::SpaceMenu)
    tour.press(TourKey::Space)
    tour.press(TourKey::Up)
    tour.press(TourKey::Tab)
    tour.press(TourKey::Tab)
    tour.press(TourKey::Tab)
    tour.press(TourKey::BackTab)
    tour.press(TourKey::Enter)
    tour.screen.contains?(Tour.send_card_title).should be_true
    tour.press(TourKey::Backspace)
    tour.screen.contains?(Tour.send_card_title).should be_false
    tour.screen.contains?("SPACE").should be_true
    tour.press(TourKey::Backspace)
    tour.screen.contains?("SPACE").should be_false
  end

  it "stops each demo after cancellation, even without a completed goal" do
    tour = InteractiveTour.new(Tour::Step::Palette)
    tour.screen.contains?("· demo").should be_true
    tour.palette
    tour.press(TourKey::Escape)
    tour.screen.contains?("· demo").should be_false
    tour.screen.contains?("COMMANDS").should be_false
    tour.completed?.should be_false
    menu = InteractiveTour.new(Tour::Step::SpaceMenu)
    menu.press(TourKey::Space)
    menu.press(TourKey::Escape)
    menu.screen.contains?("SPACE").should be_false
    menu.completed?.should be_false
  end

  it "shows the real grouped results and shortcut, and counts only a tab pick" do
    tour = InteractiveTour.new(Tour::Step::Palette)
    tour.palette
    tour.type(Tour::PALETTE_DEMO_QUERY)
    tour.selection.should eq("history.compare")
    tour.screen.contains?("THIS TAB").should be_true
    tour.screen.contains?("APP").should be_true
    route = Gori::Hotkeys.menu_path(Gori::Verbs.registry, "history.compare", steps: true).not_nil!
    tour.screen.contains?(route).should be_true
    tour.click("Settings: Companion")
    tour.completed?.should be_false
    tour.palette
    tour.type("comp")
    tour.press(TourKey::Enter)
    tour.completed?.should be_true
  end

  it "keeps an empty search open for correction and follows a palette jump into the body" do
    tour = InteractiveTour.new(Tour::Step::Practice, 40, 16)
    tour.palette
    tour.type("loggerz")
    tour.press(TourKey::Up)
    tour.press(TourKey::Down)
    tour.press(TourKey::Enter)
    tour.screen.contains?("no commands match").should be_true
    tour.press(TourKey::Backspace)
    tour.selection.should eq("tab.history")
    tour.click("Go to History")
    tour.screen.contains?("3:History").should be_true
    tour.screen.contains?(" BODY ").should be_true
  end

  it "keeps the active tab and typed text visible at the floor and cycles focus both ways" do
    tour = InteractiveTour.new(Tour::Step::Practice, 40, 16)
    tour.type("5")
    tour.screen.contains?("5:Repeater").should be_true
    tour.press(TourKey::Down)
    tour.screen.contains?("SUBTABS").should be_true
    tour.press(TourKey::Tab)
    tour.screen.contains?(" BODY ").should be_true
    tour.press(TourKey::Tab)
    tour.screen.contains?(" READ ").should be_true
    tour.type("iabcdefghijk")
    tour.screen.contains?(" INS ").should be_true
    tour.screen.contains?("hijk").should be_true
    tour.press(TourKey::Escape)
    tour.press(TourKey::Tab)
    tour.screen.contains?(" TABS ").should be_true
    tour.press(TourKey::BackTab)
    tour.screen.contains?(" READ ").should be_true
    tour.type("[")
    tour.screen.contains?("4:Intercept").should be_true
    tour.type("]")
    tour.screen.contains?("5:Repeater").should be_true
  end

  it "teaches the rebound Insert key and keeps the text across mode changes" do
    previous = Gori::Settings.keymap_overrides
    Gori::Settings.keymap_overrides = {"editor.insert" => ["ctrl-y"]}
    tour = InteractiveTour.new(Tour::Step::Edit, 40, 16)
    tour.screen.contains?("Ctrl+Y").should be_true
    tour.press(TourKey::LowerY, Termisu::Input::Modifier::Ctrl)
    tour.type("test")
    tour.press(TourKey::Escape)
    tour.completed?.should be_true
    tour.press(TourKey::Enter)
    tour.screen.contains?("username=test").should be_true
  ensure
    Gori::Settings.keymap_overrides = previous if previous
  end
end
