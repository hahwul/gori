require "../spec_helper"
require "../support/memory_backend"

include Gori::Tui

describe CompactOverlay do
  it "shows only what the current row and window size accept" do
    overlay = CompactOverlay.new("demo", Gori::Store::CompactStats.new(0_i64, 0_i64, 0_i64, 0_i64, 0_i64, 0_i64, 0_i64))
    footer = ->(height : Int32) {
      backend = MemoryBackend.new(80, 1)
      overlay.shortcut_hints(Rect.new(0, 0, 80, height)).draw(Screen.new(backend), 0, 0, 80)
      backend.row(0).strip
    }
    footer.call(13).should eq("Esc:Close")
    footer.call(24).should contain("Enter/Space:Toggle")
    overlay.set_selected(CompactOverlay::OPTIONS.size)
    footer.call(24).should contain("←→:Keep  Enter/Space:Next")
    overlay.move(1)
    footer.call(24).should contain("Enter/Space:Review")
    footer.call(24).should_not contain(":Keep")
  end

  it "draws the whole plan or a resize hint and only hit-tests interior rows" do
    overlay = CompactOverlay.new("demo", Gori::Store::CompactStats.new(0_i64, 0_i64, 0_i64, 0_i64, 0_i64, 0_i64, 0_i64))
    short = MemoryBackend.new(80, 13)
    short_area = Rect.new(0, 0, 80, 13)
    overlay.overlay_box(short_area).should be_nil
    overlay.render(Screen.new(short), short_area)
    short.contains?("compress needs a larger window").should be_true

    full = MemoryBackend.new(80, 14)
    full_area = Rect.new(0, 0, 80, 14)
    overlay.render(Screen.new(full), full_area)
    box = overlay.overlay_box(full_area).not_nil!
    run_y = box.y + 3 + CompactOverlay::OPTIONS.size + 1
    full.row(run_y).should contain("[ Compress ]")
    overlay.row_at(box, box.x + 3, run_y).should eq(CompactOverlay::OPTIONS.size + 1)
    overlay.row_at(box, box.x, run_y).should be_nil
    overlay.row_at(box, box.right - 1, run_y).should be_nil
  end
end
