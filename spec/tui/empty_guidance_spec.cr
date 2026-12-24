require "../support/settings"
require "../../src/gori/tui/empty_guidance"
require "../support/memory_backend"

include Gori::Tui

describe EmptyGuidance do
  it "keeps the complete shortcut before the detail when space runs out" do
    guide = EmptyGuidance.new("No rows", "Try again", "Retry", Shortcut.new("Ctrl+R", "^R"))
    b = MemoryBackend.new(20, 6)
    guide.render(Screen.new(b), Rect.new(3, 2, 11, 2), centered: true)
    b.row(2).strip.should eq("No rows")
    b.row(3).strip.should eq("^R   Retry")
    b.row(4).strip.should be_empty
    b.contains?("Try again").should be_false
    guide.render(Screen.new(b), Rect.new(3, 0, 9, 1))
    b.row(0).strip.should eq("No rows")
    b.row(1).strip.should be_empty
  end

  it "aligns a warning with the list and respects its inset and background" do
    b = MemoryBackend.new(48, 10)
    guide = EmptyGuidance.new("Unavailable", "Could not load", "Retry", Shortcut.new("r", "r"))
    guide.render(Screen.new(b), Rect.new(2, 1, 40, 8), warning: true, bg: Theme.panel)
    b.row(2).should start_with("   ▎ Unavailable")
    b.fg_at(3, 2).should eq(Theme.yellow)
    b.bg_at(5, 3).should eq(Theme.panel)
    b.bg_at(6, 5).should eq(Theme.yellow)
    b.row(6).strip.should be_empty
  end

  it "keeps a wide label inside the pane and omits a key that cannot fit" do
    b = MemoryBackend.new(12, 4)
    guide = EmptyGuidance.new("알림", "Help", "Back", Shortcut.new("Ctrl+Alt+F", "Ctrl+Alt+F"))
    guide.render(Screen.new(b), Rect.new(2, 0, 6, 4), centered: true)
    b.row(0).index('알').should eq(3)
    b.row(3).strip.should eq("Back")
  end
end
