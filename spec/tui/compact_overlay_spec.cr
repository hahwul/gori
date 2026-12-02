require "../spec_helper"
require "../support/memory_backend"

include Gori::Tui

describe CompactOverlay do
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
