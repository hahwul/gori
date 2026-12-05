require "../spec_helper"
require "../support/memory_backend"
require "../support/scripted_terminal"

private class SettingsWizard < Gori::Tui::SetupWizard
  getter save_error : String?

  def initialize(*, first_run : Bool)
    super(ScriptedTerminal.allocate, first_run: first_run)
    @backend = MemoryBackend.new(100, 32)
    @port = "0"
  end

  def screen_text : String
    @backend.as(MemoryBackend).grid.map(&.join).join('\n')
  end
end

private def with_wizard_settings(&)
  root = File.tempname("gori-wizard-settings")
  Dir.mkdir(root)
  previous = Gori::Settings.path_override
  path = File.join(root, "settings.json")
  Gori::Settings.path_override = path
  yield path
ensure
  Gori::Settings.path_override = previous
  Gori::Settings.load
  FileUtils.rm_rf(root) if root
end

private def run_wizard_and_skip(*, first_run : Bool) : String?
  escape = Termisu::Event::Key.new(Termisu::Input::Key::Escape)
  ScriptedTerminal.load([] of ScriptedTerminal::Step, [escape] of Termisu::Event::Any)
  SettingsWizard.new(first_run: first_run).run
end

describe Gori::Tui::SetupWizard do
  it "keeps an existing settings file byte for byte when skipped" do
    with_wizard_settings do |path|
      contents = %({   "theme": "default"   }\n)
      File.write(path, contents)
      Gori::Settings.load

      run_wizard_and_skip(first_run: false).should be_nil

      File.read(path).should eq(contents)
      File.exists?("#{path}.write.lock").should be_false
    end
  end

  it "creates a settings file when the first-run wizard is skipped" do
    with_wizard_settings do |path|
      Gori::Settings.load

      run_wizard_and_skip(first_run: true).should be_nil

      JSON.parse(File.read(path)).as_h?.should_not be_nil
    end
  end

  it "preserves settings created by another process after startup" do
    with_wizard_settings do |path|
      Gori::Settings.load
      contents = %({ "theme": "default" }\n)
      File.write(path, contents)

      run_wizard_and_skip(first_run: true).should be_nil

      File.read(path).should eq(contents)
    end
  end

  it "shows the IPv6 address and port separately in the review" do
    with_wizard_settings do |path|
      File.write(path, %({"network":{"bind_host":"::1","bind_port":0}}))
      Gori::Settings.load
      wizard = SettingsWizard.new(first_run: false)
      enter = Termisu::Event::Key.new(Termisu::Input::Key::Enter)
      escape = Termisu::Event::Key.new(Termisu::Input::Key::Escape)
      steps = Array(ScriptedTerminal::Step).new(4, enter)
      steps << -> do
        wizard.screen_text.should match(/Proxy default +\[::1\]:0/)
        nil
      end
      ScriptedTerminal.load(steps, [escape] of Termisu::Event::Any)

      wizard.run.should be_nil
    end
  end

  it "saves staged choices after the operator repairs an unreadable profile" do
    with_wizard_settings do |path|
      Dir.mkdir(path)
      Gori::Settings.load
      wizard = SettingsWizard.new(first_run: false)
      enter = Termisu::Event::Key.new(Termisu::Input::Key::Enter)
      escape = Termisu::Event::Key.new(Termisu::Input::Key::Escape)
      steps = Array(ScriptedTerminal::Step).new(5, enter)
      steps << -> do
        wizard.save_error.should_not be_nil
        Dir.delete(path)
        File.write(path, %({"env":{"syntax":"bare"},"network":{"bind_port":8123},"update":{"check_enabled":false}}))
        nil
      end
      steps << enter
      ScriptedTerminal.load(steps, [escape] of Termisu::Event::Any)

      wizard.run.should be_nil

      saved = JSON.parse(File.read(path))
      saved["network"]["bind_port"].as_i.should eq(0)
      saved["update"]["check_enabled"].as_bool.should be_false
    end
  end
end
