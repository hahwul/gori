require "../../support/tui_contract"

private class PrivacyTerminal < Termisu
  getter last_title : String?

  def size : {Int32, Int32}
    {100, 40}
  end

  def title=(title : String) : Nil
    @last_title = title
  end

  def hide_cursor : Nil
  end

  def set_cursor(x : Int32, y : Int32, visible : Bool? = true, blink : Bool? = nil,
                 shape : Termisu::Terminal::Cursor::Shape? = nil) : Nil
  end
end

private class PrivacyBackend < MemoryBackend
  getter frames = [] of Symbol

  def flush(sync : Bool = false) : Nil
    @frames << if grid.all?(&.all?(' '))
      :blank
    elsif contains?("PRIVACY ON")
      :protected
    else
      :ordinary
    end
  end
end

# Exercise the event funnel (including paste boundaries) and the actual render
# branch. Replace only terminal I/O and use the same grid across transitions.
private class PrivacyRunner < Gori::Tui::Runner
  def prepare : Nil
    @backend = PrivacyBackend.new(100, 40)
    @active_tab = :history
    history_controller.view.rows << Gori::Store::FlowRow.new(1_i64, 1_i64,
      "https", "GET", "host-secret.test", 443, "/path-secret", 200, 456_i64, Gori::Store::FlowState::Complete)
  end

  def paint : PrivacyBackend
    render
    @backend.as(PrivacyBackend)
  end

  def fail_frame : Nil
    @safe_frame = Exception.new("error-secret")
  end

  def press(key : Termisu::Input::Key, mods : Termisu::Input::Modifier = :none) : Nil
    handle(TuiContract.key(key, mods))
  end

  def resize(width : Int32, height : Int32) : Nil
    handle(Termisu::Event::Resize.new(width, height))
  end

  def command(action : String) : Nil
    press(:lower_p, :ctrl)
    "privacy #{action}".each_char { |char| handle(TuiContract.plain(char)) }
    press(:enter)
  end
end

private def with_privacy_runner(&)
  old_path = Gori::Settings.path_override
  title = Gori::Settings.terminal_title
  fields = Gori::Settings.privacy_fields
  clipboard = Gori::Settings.clipboard_osc52?
  register = Gori::Tui::Register.text
  linewise = Gori::Tui::Register.linewise?
  Gori::Settings.terminal_title = "project"
  Gori::Settings.privacy_fields = Gori::Settings::DEFAULT_PRIVACY_FIELDS.dup
  Gori::Settings.clipboard_osc52 = false
  Gori::Tui::Register.store("unchanged")
  TuiContract.with_session("project-secret") do |session, root|
    Gori::Settings.path_override = File.join(root, "settings.json")
    terminal = PrivacyTerminal.allocate
    runner = PrivacyRunner.new(session, terminal)
    runner.prepare
    yield runner, terminal, session.project.name
  end
ensure
  Gori::Settings.path_override = old_path
  Gori::Settings.terminal_title = title if title
  Gori::Settings.privacy_fields = fields if fields
  Gori::Settings.clipboard_osc52 = clipboard unless clipboard.nil?
  register ? Gori::Tui::Register.store(register, linewise || false) : Gori::Tui::Register.clear
end

describe "Privacy Mode in the TUI shell" do
  it "finishes clearing the old screen before the badge can appear, once per entry" do
    with_privacy_runner do |runner|
      backend = runner.paint
      2.times do
        backend.frames.clear
        runner.command("toggle")
        runner.paint
        runner.paint
        backend.frames.should eq([:blank, :protected, :protected])
        runner.command("toggle")
        runner.paint
        runner.press(:lower_y)
        runner.paint
      end
    end
  end

  it "takes over input, clears previous content and keeps the title neutral until a deliberate exit" do
    with_privacy_runner do |runner, terminal, project|
      runner.paint
      initial_title = terminal.last_title.to_s
      initial_title.should contain(project)
      runner.command("toggle")
      protected_frame = runner.paint
      protected_frame.contains?("PRIVACY ON").should be_true
      protected_frame.contains?("host-01").should be_true
      protected_frame.contains?("secret").should be_false
      terminal.last_title.should eq("gori - Privacy")
      runner.press(:lower_y)
      runner.press(:lower_y)
      Gori::Tui::Register.text.should eq("unchanged")
      runner.fail_frame
      runner.paint.contains?("View hidden").should be_true
      runner.paint.contains?("secret").should be_false
      runner.command("toggle")
      runner.paint.contains?("LEAVE PRIVACY MODE?").should be_true
      runner.resize(20, 5)
      runner.resize(100, 40)
      runner.press(:lower_y)
      runner.paint.contains?("LEAVE PRIVACY MODE?").should be_true
      runner.fail_frame
      runner.paint.contains?("View hidden").should be_true
      runner.press(:lower_y)
      runner.paint.contains?("LEAVE PRIVACY MODE?").should be_true
      runner.press(:paste_start)
      runner.press(:lower_y)
      runner.press(:paste_end)
      runner.paint.contains?("LEAVE PRIVACY MODE?").should be_true
      runner.press(:escape)
      runner.paint.contains?("host-01").should be_true
      runner.command("toggle")
      runner.paint
      runner.press(:lower_y)
      runner.paint.contains?("PRIVACY ON").should be_false
      terminal.last_title.should eq(initial_title)
    end
  end

  it "reaches configuration and reset through the protected command palette" do
    with_privacy_runner do |runner, terminal|
      runner.paint
      runner.command("toggle")
      runner.paint.contains?("GET").should be_true
      runner.command("configure")
      runner.paint.contains?("VISIBLE FIELDS").should be_true
      runner.press(:space)
      runner.press(:enter)
      runner.paint.contains?("GET").should be_false
      runner.command("reset")
      runner.paint.contains?("RESET PRIVACY FIELDS?").should be_true
      runner.press(:escape)
      runner.paint.contains?("GET").should be_false
      runner.command("reset")
      runner.paint
      runner.press(:lower_y)
      runner.paint.contains?("GET").should be_true
      runner.paint.contains?("secret").should be_false
      terminal.last_title.should eq("gori - Privacy")
    end
  end

  it "leaves a shell title alone and clears a prior project title even on a same-batch preference change" do
    with_privacy_runner do |runner, terminal, project|
      Gori::Settings.terminal_title = "off"
      runner.paint
      runner.command("toggle")
      runner.paint
      terminal.last_title.should be_nil
      runner.command("toggle")
      runner.paint
      runner.press(:lower_y)
      Gori::Settings.terminal_title = "project"
      runner.paint
      terminal.last_title.to_s.should contain(project)
      Gori::Settings.terminal_title = "off"
      runner.command("toggle")
      runner.paint
      terminal.last_title.should eq("𝓰𝓸𝓻𝓲")
    end
  end
end
