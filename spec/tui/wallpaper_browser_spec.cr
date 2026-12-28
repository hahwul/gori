require "../support/wallpapers"
require "../../src/gori/tui/wallpaper_browser"
require "../support/memory_backend"

include Gori::Tui

describe WallpaperBrowser do
  it "scrolls long lists in both layouts, clips the preview and hit-tests the visible rows" do
    with_wallpapers do |dir|
      40.times do |i|
        File.write(File.join(dir, "pic-#{i.to_s.rjust(2, '0')}.txt"), ("A" * 55 + "\n") * 14)
      end
      browser = WallpaperBrowser.new(CustomWallpaper.choices, "stars")
      browser.move(99)
      browser.choice.should eq("custom:pic-39")
      [{80, 24}, {40, 13}, {120, 36}].each do |w, h|
        grid = MemoryBackend.new(w, h)
        box = Rect.new(2, 1, w - 4, h - 2)
        browser.render(Screen.new(grid), box, true)
        grid.contains?("pic-39.txt").should be_true
        grid.contains?("55×14").should be_true
        grid.contains?("Resize").should be_true
        grid.contains?("AAAA").should be_true
        grid.row(0).strip.should be_empty
        grid.row(h - 1).strip.should be_empty
        grid.grid.each(&.[box.right].should(eq(' ')))
        browser.click(box, box.x + 3, box.y + 2)
        browser.choice.should_not eq("custom:pic-39")
        browser.move(99)
      end
    end
  end

  it "shows the current file size and actual fit even when the thumbnail is cropped" do
    with_wallpapers do |dir|
      File.write(File.join(dir, "ridge.txt"), ("^" * 109 + "\n") * 8)
      browser = WallpaperBrowser.new(CustomWallpaper.choices, "custom:ridge")
      grid = MemoryBackend.new(160, 48)
      browser.render(Screen.new(grid), Rect.new(40, 4, 80, 24), false)
      grid.contains?("109×8 · Below · cropped preview").should be_true
    end
  end
end
