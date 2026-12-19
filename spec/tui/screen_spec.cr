require "../spec_helper"
require "../support/memory_backend"

include Gori::Tui

describe Gori::Tui::Screen do
  it "clears both displaced cells when one wide glyph covers two others" do
    backend = MemoryBackend.new(4, 1)
    screen = Screen.new(backend)
    screen.text(0, 0, "한글", Theme.text)
    screen.cell(1, 0, "👩‍💻", Theme.text)
    backend.cont_grid[0].should eq([false, false, true, false])
    backend.cluster_grid[0].should eq([" ", "👩‍💻", " ", " "])
    screen.cell(3, 0, '!', Theme.text)
    backend.cont_grid[0][2].should be_true
  end

  it "notices the right half of wide ink touching the companion's area" do
    screen = Screen.new(MemoryBackend.new(6, 1))
    screen.watch = [Rect.new(3, 0, 2, 1)]
    screen.cell(2, 0, 'a', Theme.text)
    screen.cell(3, 0, ' ', Theme.text)
    screen.inked?.should be_false
    screen.cell(2, 0, '한', Theme.text)
    screen.inked?.should be_true
  end

  it "fits explicit widths to the last physical cell just like styled text" do
    backend = MemoryBackend.new(5, 3)
    screen = Screen.new(backend)
    ["abcdef", "a한글", "a\tb"].each_with_index do |text, y|
      screen.text(3, y, text, Theme.text, width: 20).should eq(5)
      backend.row(y).should eq("   a…")
    end
  end

  it "hides an off-screen IME cursor even when an underlying field requested one" do
    screen = Screen.new(MemoryBackend.new(5, 2))
    [{-1, 0}, {0, -1}, {5, 1}, {4, 2}].each do |x, y|
      screen.cursor(4, 1)
      screen.desired_cursor.should eq({4, 1})
      screen.cursor(x, y)
      screen.desired_cursor.should be_nil
    end
  end
end
