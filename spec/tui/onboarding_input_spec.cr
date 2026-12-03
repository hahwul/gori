require "../spec_helper"
require "../support/memory_backend"
require "../support/scripted_terminal"

include Gori::Tui

private alias Mouse = Termisu::Event::Mouse
private alias Key = Termisu::Input::Key

private class ReviewWizard < SetupWizard
  getter saves = 0

  def initialize
    super(ScriptedTerminal.allocate)
    @backend = MemoryBackend.new(100, 32)
    @step = Step::Review
  end

  def click_skip(button : Mouse::Button) : Nil
    box = step_card(*@backend.size)
    handle_event(Mouse.new(box.x + 4, box.y + REVIEW_OFFER_ROW + 2, button))
  end

  private def finish : Nil
    @saves += 1
  end
end

private class InputTutorial < Tutorial
  def initialize
    super(ScriptedTerminal.allocate)
    @backend = MemoryBackend.new(100, 32)
    render
  end

  def step_name : String
    @step.to_s
  end

  def click_start(button : Mouse::Button) : Nil
    handle_event(Mouse.new(@next_btn.x + 2, @next_btn.y + 1, button))
  end

  def resize(height : Int32) : Nil
    @backend = MemoryBackend.new(100, height)
    render
  end

  def next_key : Nil
    handle_event(Termisu::Event::Key.new(Key::LowerN, char: 'n'))
  end
end

describe "onboarding input" do
  it "saves setup from the selected review row only on a left click" do
    wizard = ReviewWizard.new
    {Mouse::Button::Right, Mouse::Button::Middle, Mouse::Button::Button4}.each do |button|
      wizard.click_skip(button)
      wizard.saves.should eq(0)
    end
    wizard.click_skip(Mouse::Button::Left)
    wizard.saves.should eq(1)
  end

  it "starts the tour from the footer only on a left click" do
    tutorial = InputTutorial.new
    tutorial.click_start(Mouse::Button::Right)
    tutorial.step_name.should eq("Welcome")
    tutorial.click_start(Mouse::Button::Left)
    tutorial.step_name.should eq("Navigate")
  end

  it "keeps the current lesson while the terminal is too short to draw it" do
    tutorial = InputTutorial.new
    tutorial.resize(12)
    tutorial.next_key
    tutorial.step_name.should eq("Welcome")

    tutorial.resize(32)
    tutorial.next_key
    tutorial.step_name.should eq("Navigate")
  end
end
