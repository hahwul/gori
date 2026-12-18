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

  it "re-estimates the size line as checkboxes and the keep cycler move" do
    mb = 1_048_576_i64
    stats = Gori::Store::CompactStats.new(1000 * mb, 600 * mb, 100 * mb, 0_i64, 0_i64, 0_i64, 2_000_i64,
      pruned: {50_000 => Gori::Store::PrunedBytes.new(row_bytes: 50 * mb)})
    overlay = CompactOverlay.new("demo", stats)
    line = -> {
      backend = MemoryBackend.new(80, 24)
      area = Rect.new(0, 0, 80, 24)
      overlay.render(Screen.new(backend), area)
      backend.row(overlay.overlay_box(area).not_nil!.y + 2).strip.strip('│').strip
    }
    line.call.should match(/^1000MB → ~400MB +−600MB \(60%\)$/)
    overlay.toggle # response bodies off: nothing left to reclaim
    line.call.should eq("1000MB · nothing to reclaim")
    overlay.set_selected(CompactOverlay::OPTIONS.size)
    overlay.adjust(1) # keep newest 50,000
    line.call.should match(/^1000MB → ~950MB +−50MB \(5%\)$/)
  end

  it "never lets the size line's halves overlap on the narrowest card" do
    row = ->(before : Int64, after : Int64) {
      overlay = CompactOverlay.new("demo", Gori::Store::CompactStats.new(before, before - after, 0_i64, 0_i64, 0_i64, 0_i64, 0_i64))
      backend = MemoryBackend.new(38, 24)
      area = Rect.new(0, 0, 38, 24)
      box = overlay.overlay_box(area).not_nil!
      box.w.should eq(34)
      overlay.render(Screen.new(backend), area)
      backend.row(box.y + 2)[box.x + 1, box.w - 2]
    }
    mb = 1_048_576_i64
    gb = mb * 1024
    # The widest pair Fmt.size spells under 10 TB still leaves a one-column gap.
    row.call(gb * 1023, mb * 1000).should eq(" 1023GB → ~1000MB −1022GB (99%) ")
    # Past that the delta is dropped and the after-figure stays whole.
    row.call(gb * 20_000, gb * 10_000).should eq(" 20000GB → ~10000GB" + " " * 13)
  end
end
