require "../support/unit"
require "../../src/gori/tui/undo_history"

include Gori::Tui

private record WeightedStep, retained_bytes : Int64

describe Gori::Tui::UndoHistory do
  it "keeps the boundary and drops as many oldest steps as necessary" do
    first = WeightedStep.new(1_i64)
    second = WeightedStep.new(UndoHistory::MAX_BYTES - 1)
    steps = [first, second]
    UndoHistory.trim(steps)
    steps.should eq([first, second])
    newest = WeightedStep.new(2_i64)
    steps << newest
    UndoHistory.trim(steps)
    steps.should eq([newest])
  end

  it "can undo a single edit larger than the entire budget" do
    newest = WeightedStep.new(Int32::MAX.to_i64 + 1)
    steps = [WeightedStep.new(1_i64), newest]
    UndoHistory.trim(steps)
    steps.should eq([newest])
  end
end
