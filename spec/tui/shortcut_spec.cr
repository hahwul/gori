require "../support/tui_contract"
require "../support/fake_context"

include Gori::Tui

describe Shortcut do
  it "parses only complete chords for search, leaving action names and punctuation intact" do
    {"Ctrl+Option+R", "ctrl-alt-r", "⌥^R", "Alt+Ctrl+r"}.each do |label|
      Shortcut.search_chord(label).should eq(Gori::Verb::Chord.new("r", ctrl: true, alt: true))
    end
    Shortcut.search_chord("⇧↹").should eq(Gori::Verb::Chord.new("tab", shift: true))
    Shortcut.search_chord("↵").should eq(Gori::Verb::Chord.new("enter"))
    Shortcut.search_chord("⌥↑").should eq(Gori::Verb::Chord.new("up", alt: true))
    Shortcut.search_chord("\xff").should be_nil
    Shortcut.search_chord("Ctrl++").should eq(Gori::Verb::Chord.new("+", ctrl: true))
    Shortcut.search_chord("ctrl--").should eq(Gori::Verb::Chord.new("-", ctrl: true))
    Shortcut.search_chord("/").should eq(Gori::Verb::Chord.new("/"))
    {"Ctrl+", "Ctrl-Ctrl-X", "Copy", "shift-leftover", "한글"}.each do |label|
      Shortcut.search_chord(label).should be_nil
    end
  end

  it "preserves both modifiers and measures the whole key in terminal cells" do
    key = Gori::Verb::Chord.new("r", ctrl: true, alt: true)
    mac = Shortcut.chord(key, false, Gori::Verb::OsProfile::Os::Darwin)
    mac.full.should eq("Ctrl+Option+R")
    mac.compact.should eq("⌥^R")
    mac.fit(Screen.draw_width(mac.compact) - 1).should be_nil
    pc = Shortcut.chord(key, true, Gori::Verb::OsProfile::Os::Windows)
    pc.full.should eq("Ctrl+Alt+R")
    pc.fit(9).should be_nil
    Shortcut.new("한글", "키").fit(3).should eq("키")
  end

  it "uses a menu only where the command is actually listed" do
    registry = Gori::Verbs.registry
    previous = Gori::Settings.keymap_overrides
    Gori::Settings.keymap_overrides = {"intercept.filter" => [] of String}
    here = ActionContext.capture(registry, detail: false, focus: :body,
      scope: Gori::Verb::Scope::Help, pane_section: :common)
    menu = Shortcut::Menu.new(here, FakeExecContext.new)
    Shortcut.guide(registry, "intercept.filter", menu).should be_nil
    route = Shortcut.guide(registry, "intercept.filter", ascii: true).not_nil!
    route.full.should start_with("Space -> ")
    route.compact.should eq(route.full)
  ensure
    Gori::Settings.keymap_overrides = previous if previous
  end

  it "keeps Help and the tutorial current after a key is displaced" do
    previous = Gori::Settings.keymap_overrides
    registry = Gori::Verbs.registry
    Gori::Settings.keymap_overrides = {"intercept.direction" => ["/"]}
    route = Gori::Hotkeys.menu_path(registry, "intercept.filter").not_nil!
    row = HelpView.shortcut_rows(registry).find!(&.b.==("Condition"))
    row.a.should eq(route)
    Tutorial.reach(registry, "intercept.filter").should eq(Gori::Hotkeys.menu_path(registry, "intercept.filter", steps: true))
    Gori::Settings.keymap_overrides = {"intercept.filter" => ["ctrl-y"]}
    Tutorial.reach(registry, "intercept.filter").should eq("Ctrl+Y")
    Shortcut.expand(registry, "{intercept.filter} condition").should eq("^Y condition")
  ensure
    Gori::Settings.keymap_overrides = previous if previous
  end

  it "drops a cleared or typed marker key while retaining the independent Sets command" do
    previous = Gori::Settings.keymap_overrides
    registry = Gori::Verbs.registry
    Gori::Settings.keymap_overrides = {"fuzz.attach-chain" => ["z"]}
    ChainPeek.hints(registry, fuzzer: true, typing: false).plain.should contain("z:Edit")
    ChainPeek.hints(registry, fuzzer: true, typing: true).plain.should eq("Ctrl+O:Sets")
    Gori::Settings.keymap_overrides = {"fuzz.attach-chain" => [] of String}
    ChainPeek.hints(registry, fuzzer: true, typing: false).plain.should eq("Ctrl+O:Sets")
  ensure
    Gori::Settings.keymap_overrides = previous if previous
  end
end
