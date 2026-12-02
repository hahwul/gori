require "../spec_helper"
require "../support/memory_backend"

include Gori::Tui

describe "ProjectPicker.initial_selection" do
  it "opens on the most recently used project when one exists" do
    ProjectPicker.initial_selection(2).should eq(3) # below New / Temp / Search
  end

  it "opens on + New project when there is nothing to reopen" do
    ProjectPicker.initial_selection(0).should eq(0)
  end
end

# The picker re-reads the registry on a poll (`tick_registry`) and reloads only when this moves:
# a peer's create or rename does, the mtime order a capture elsewhere shuffles does not.
describe "ProjectPicker.roster" do
  it "moves on a create or a rename, not on a reorder" do
    a = Gori::Project.new("a", "/r/a/gori.db")
    b = Gori::Project.new("b", "/r/b/gori.db")
    ProjectPicker.roster([a, b]).should eq(ProjectPicker.roster([b, a]))
    ProjectPicker.roster([a, b]).should_not eq(ProjectPicker.roster([a]))
    ProjectPicker.roster([a, b]).should_not eq(ProjectPicker.roster([a, Gori::Project.new("b2", "/r/b/gori.db")]))
  end
end

private class CompressProjectPicker < ProjectPicker
  getter mode : Symbol

  def prepare : CompactOverlay
    @mode = :compress
    @compact_project = Gori::Project.new("demo", "/demo/gori.db")
    @compact = CompactOverlay.new("demo", Gori::Store::CompactStats.new(0_i64, 0_i64, 0_i64, 0_i64, 0_i64, 0_i64, 0_i64))
  end

  def resize(h : Int32) : Nil
    @backend = MemoryBackend.new(80, h)
  end

  def press(key : Termisu::Input::Key) : Nil
    handle_compress(Termisu::Event::Key.new(key))
  end
end

describe "ProjectPicker compression after a resize" do
  it "keeps the plan and selection until the card is visible again" do
    picker = CompressProjectPicker.allocate
    overlay = picker.prepare
    picker.resize(10)
    picker.press(Termisu::Input::Key::Space)
    overlay.plan.response_bodies.should be_true

    # A previously selected Compress button cannot open the confirmation while hidden.
    overlay.set_selected(CompactOverlay::OPTIONS.size + 1)
    picker.press(Termisu::Input::Key::Enter)
    picker.mode.should eq(:compress)
    picker.press(Termisu::Input::Key::Up)
    overlay.on_run_row?.should be_true

    picker.resize(24)
    picker.press(Termisu::Input::Key::Enter)
    picker.mode.should eq(:confirm)
  end

  it "still allows Escape while the card is hidden" do
    picker = CompressProjectPicker.allocate
    picker.prepare
    picker.resize(10)
    picker.press(Termisu::Input::Key::Escape)
    picker.mode.should eq(:list)
  end
end
