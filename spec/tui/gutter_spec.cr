require "../support/settings"
require "../../src/gori/tui/gutter"
require "../support/memory_backend"

include Gori::Tui

describe Gori::Tui::Gutter do
  it "accounts for decimal boundaries including the maximum line count" do
    [-100, 0, 9, 10, 99, 100, 999, 1000, Int32::MAX].each do |n|
      Gutter.width(n).should eq({n.to_s.size, 2}.max + 1)
    end
  end

  it "matches padded text when clipped on either side of the screen" do
    numbers = [0, 10, 99, 2345, Int32::MAX - 1]
    [-3, 0, 6].each do |x|
      (0..12).each do |w|
        actual = MemoryBackend.new(12, numbers.size)
        reference = MemoryBackend.new(12, numbers.size)
        screen, expected = Screen.new(actual), Screen.new(reference)
        numbers.each_with_index do |line, y|
          Gutter.draw(screen, x, y, line, w, y.even?).should eq(x + w)
          expected.text(x, y, (line + 1).to_s.rjust(w - 1), y.even? ? Theme.text : Theme.muted, width: w)
        end
        actual.cluster_grid.should eq(reference.cluster_grid)
        actual.fg_grid.should eq(reference.fg_grid)
      end
    end
  end
end
