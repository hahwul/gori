require "../support/settings"
require "../../src/gori/tui/brand"
require "../../src/gori/tui/mouse_drag"
require "../../src/gori/tui/project_picker"
require "../support/memory_backend"

private alias Picker = Gori::Tui::ProjectPicker
private alias Key = Termisu::Input::Key
private alias Mod = Termisu::Input::Modifier

private def key(k : Key, mods : Mod = Mod::None, char : Char? = nil) : Termisu::Event::Key
  Termisu::Event::Key.new(k, mods, char)
end

private class PickerThemeView < Gori::Tui::SettingsView
  getter saves = 0

  def save : String
    @saves += 1
    "saved"
  end
end

private class PreferencesProjectPicker < Picker
  getter mode : Symbol

  def prepare : Nil
    @backend = MemoryBackend.new(80, 9)
    @preferences = Gori::Tui::PreferencesView.new(Set{:theme})
    @preferences.open(:theme)
    @theme_card = PickerThemeView.new
    @mode = :settings
  end

  def resize(height : Int32) : Nil
    @backend = MemoryBackend.new(80, height)
  end

  def press(key : Key, mods : Mod = Mod::None) : Nil
    event = Termisu::Event::Key.new(key, mods)
    @mode == :theme ? handle_theme(event) : handle_preferences(event)
  end

  def theme_saves : Int32
    @theme_card.as(PickerThemeView).saves
  end
end

describe "ProjectPicker settings visibility" do
  it "waits for a visible preferences form before opening the theme list" do
    picker = PreferencesProjectPicker.allocate
    picker.prepare
    picker.press(Key::Enter)
    picker.mode.should eq(:settings)

    picker.resize(24)
    picker.press(Key::Enter)
    picker.mode.should eq(:theme)
  end

  it "previews a random theme before opening a project and restores it on Escape" do
    active = Gori::Tui::Theme.active_name
    saved = Gori::Settings.theme
    begin
      Gori::Settings.theme = "goridark"
      Gori::Tui::Theme.apply("goridark")
      picker = PreferencesProjectPicker.allocate
      picker.prepare
      picker.resize(24)
      picker.press(Key::Enter)
      picker.press(Key::LowerR, Mod::Ctrl)
      Gori::Tui::Theme.active_name.should eq("goridark")

      picker.press(Key::LowerR)
      Gori::Tui::Theme.active_name.should_not eq("goridark")
      Gori::Settings.theme.should eq("goridark")
      picker.theme_saves.should eq(0)
      picker.press(Key::Escape)
      Gori::Tui::Theme.active_name.should eq("goridark")
      picker.mode.should eq(:settings)
    ensure
      Gori::Settings.theme = saved
      Gori::Tui::Theme.apply(active)
    end
  end

  it "keeps the theme preview unsaved after shrinking and still handles Escape" do
    picker = PreferencesProjectPicker.allocate
    picker.prepare
    picker.resize(24)
    picker.press(Key::Enter)
    picker.mode.should eq(:theme)

    picker.resize(6)
    picker.press(Key::Enter)
    picker.theme_saves.should eq(0)
    picker.mode.should eq(:theme)
    picker.press(Key::Escape)
    picker.mode.should eq(:settings)
  end
end

describe "ProjectPicker.settings_key?" do
  it "is ctrl-comma, whatever the search holds" do
    Picker.settings_key?(key(Key::Comma, Mod::Ctrl), "").should be_true
    Picker.settings_key?(key(Key::Comma, Mod::Ctrl), "api").should be_true
  end

  # tmux with extended-keys off delivers Ctrl+comma as a bare comma.
  it "takes a bare comma on an empty search" do
    Picker.settings_key?(key(Key::Comma, Mod::None, ','), "").should be_true
  end

  it "leaves a comma inside a search as text" do
    Picker.settings_key?(key(Key::Comma, Mod::None, ','), "a").should be_false
  end

  # A terminal that reports modifiers on text keys sends Shift+comma as this key with `<`.
  it "takes no modified comma but ctrl's" do
    Picker.settings_key?(key(Key::Comma, Mod::Shift, '<'), "").should be_false
    Picker.settings_key?(key(Key::Comma, Mod::Meta, ','), "").should be_false
    Picker.settings_key?(key(Key::Comma, Mod::Alt, ','), "").should be_false
  end

  it "is no other key" do
    Picker.settings_key?(key(Key::Period, Mod::None, '.'), "").should be_false
    Picker.settings_key?(key(Key::LowerS, Mod::Ctrl), "").should be_false
  end

  # The picker holds a live Termisu and cannot be built here, so the order of its key ladder
  # is read off the source: below the printable arm, the bare comma is typed into the search.
  it "is asked before a printable key is typed into the search" do
    source = File.read(File.join(__DIR__, "..", "..", "src", "gori", "tui", "project_picker.cr"))
      .lines.reject(&.lstrip.starts_with?('#')).join('\n')
    ladder = source[/private def handle_list\b.*?\n    end/m].not_nil!
    asked = ladder.index("ProjectPicker.settings_key?(ev, query)").not_nil!
    asked.should be < ladder.rindex("edit_project_query(ev)").not_nil!
  end
end
