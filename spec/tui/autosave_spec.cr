require "../support/unit"
require "../../src/gori/tui/autosave"

private alias Autosave = Gori::Tui::Autosave

private class Clock
  getter now : Time::Instant = Time.instant
  getter tries = 0
  property result = Autosave::Result::Saved

  def initialize(@autosave : Autosave)
  end

  # One tick `after` the last one, over the text at `revision`.
  def tick(after : Time::Span, revision : Int32?) : Bool
    @now += after
    @autosave.tick(@now, revision) { @tries += 1; @result }
  end
end

describe Gori::Tui::Autosave do
  it "saves once typing has paused, not while it goes on" do
    clock = Clock.new(Autosave.new)
    4.times { |i| clock.tick(1.second, i) }
    clock.tries.should eq(0)
    clock.tick(1.second, 3)
    clock.tries.should eq(0)
    clock.tick(1.second, 3)
    clock.tries.should eq(1)
  end

  it "saves someone who never pauses every fifteen seconds" do
    clock = Clock.new(Autosave.new)
    32.times { |i| clock.tick(1.second, i) }
    clock.tries.should eq(2)
  end

  it "does nothing with nothing to save, and starts the pause over with the next edit" do
    clock = Clock.new(Autosave.new)
    clock.tick(1.second, 1)
    clock.tick(5.seconds, nil).should be_false
    clock.tick(1.second, 2)
    clock.tries.should eq(0)
  end

  it "tries a busy project again, and shows it until one goes through" do
    autosave = Autosave.new
    clock = Clock.new(autosave)
    clock.result = Autosave::Result::Busy
    clock.tick(1.second, 1).should be_false
    autosave.blocked?.should be_false # only waiting for the pause
    clock.tick(2.seconds, 1).should be_true
    autosave.blocked?.should be_true
    clock.tick(0.5.seconds, 1).should be_false
    clock.tries.should eq(1)
    clock.tick(0.5.seconds, 1).should be_false # still blocked: nothing to redraw
    clock.tries.should eq(2)

    clock.result = Autosave::Result::Saved
    clock.tick(2.seconds, 1).should be_true
    autosave.blocked?.should be_false
  end

  it "slows down while nothing goes through, typing or not" do
    clock = Clock.new(Autosave.new)
    clock.result = Autosave::Result::Busy
    600.times { |i| clock.tick(1.second, i) }
    # 15 s, then after 1, 2, 4, 8 and every 15.
    clock.tries.should be_close(43, 2)
  end

  it "stops at a conflict until the text is saved or dropped" do
    autosave = Autosave.new
    clock = Clock.new(autosave)
    clock.result = Autosave::Result::Conflict
    clock.tick(1.second, 1)
    clock.tick(2.seconds, 1).should be_true
    20.times { |i| clock.tick(3.seconds, i + 2) }
    clock.tries.should eq(1)
    autosave.blocked?.should be_true

    clock.tick(1.second, nil).should be_true
    autosave.blocked?.should be_false
    clock.result = Autosave::Result::Saved
    clock.tick(1.second, 40)
    clock.tick(2.seconds, 40)
    clock.tries.should eq(2)
  end

  it "stops when the operator's own save was refused" do
    autosave = Autosave.new
    clock = Clock.new(autosave)
    clock.tick(1.second, 1)
    autosave.hold.should be_true
    autosave.blocked?.should be_true
    clock.tick(20.seconds, 1).should be_false
    clock.tries.should eq(0)
  end

  # `Runner.new` owns a terminal, so what no spec can drive is read off the source.
  it "is asked by the run loop for both editors" do
    runner = File.read(File.join(__DIR__, "..", "..", "src", "gori", "tui", "runner.cr"))
    runner.should contain("dirty = true if notes_controller.autosave(now)")
    runner.should contain("dirty = true if issues_controller.autosave(now)")
  end
end
