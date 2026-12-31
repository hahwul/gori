require "../support/wallpapers"
require "../../src/gori/tui/wallpaper_browser"
require "../support/memory_backend"

include Gori::Tui

describe WallpaperBrowser do
  it "clips the list and the centred preview at their own right edges" do
    with_wallpapers do |dir|
      name = "wall-" + "b" * 40
      rows = Array.new(31) { |i| i.to_s.rjust(2, '0') * 50 }
      File.write(File.join(dir, "#{name}.txt"), rows.join('\n'))
      browser = WallpaperBrowser.new(CustomWallpaper.choices, "custom:#{name}")
      grid = MemoryBackend.new(80, 24)
      browser.render(Screen.new(grid), Rect.new(0, 0, 80, 24), false)
      # A 25-column list and a 49-column preview. The 19 visible rows
      # start six rows down and the odd horizontal crop starts on byte 26.
      grid.cluster_row(2 + Gori::Settings::PICKER_WALLPAPERS.size).should contain(name[0, 9] + "…" + name[-9..] + ".txt")
      grid.cluster_row(2).should contain("06" * 24 + "…")
      grid.cluster_row(20).should contain("24" * 24 + "…")
      grid.grid[2][78].should eq(' ')
    end
  end

  it "draws each built-in scene inside the preview pane" do
    choices = Gori::Settings::PICKER_WALLPAPERS
    browser = WallpaperBrowser.new(choices, "gold")
    Gori::Settings::PICKER_SCENES.each do |name, title|
      browser.move(1)
      browser.choice.should eq(name)
      grid = MemoryBackend.new(80, 24)
      browser.render(Screen.new(grid), Rect.new(2, 1, 76, 22), true)
      grid.contains?(title).should be_true
      grid.row(2).should contain(name)
      (3...20).any? { |y| !grid.row(y)[30, 46].strip.empty? }.should be_true
      grid.grid.each(&.[78].should(eq(' ')))
    end
  end

  it "distinguishes long filenames in both the list and the preview heading" do
    with_wallpapers do |dir|
      stem = "a" * 62
      %w[01 02].each { |n| File.write(File.join(dir, "#{stem}#{n}.txt"), n) }
      browser = WallpaperBrowser.new(CustomWallpaper.choices, "custom:#{stem}02")
      [40, 64].each do |width|
        grid = MemoryBackend.new(width, 24)
        browser.render(Screen.new(grid), Rect.new(2, 1, width - 4, 22), true)
        grid.row(2).should contain("02.txt")
        count = CustomWallpaper.choices.size
        grid.row(2).should contain("#{count}/#{count}")
        first = (3...21).find! { |y| grid.row(y).includes?("01.txt") }
        grid.row(first + 1).should contain("02.txt")
        browser.choice.should eq("custom:#{stem}02")
      end
    end
  end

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

  it "refreshes a renamed list entry at the same offset and clears the previous selection" do
    names = ["gold", "stars", "custom:summer"]
    browser = WallpaperBrowser.new(names, "gold")
    box = Rect.new(2, 1, 86, 21)
    grid = MemoryBackend.new(92, 26)
    view = Screen.new(grid)
    browser.render(view, box, false)
    grid.contains?("summer.txt").should be_true
    names[2] = "custom:winter"
    browser.move(1)
    browser.render(view, box, false)
    grid.contains?("summer.txt").should be_false
    grid.contains?("winter.txt").should be_true
    grid.bg_at(5, 3).should eq(Theme.panel)
    grid.bg_at(5, 4).should eq(Theme.accent_bg)
  end

  it "refits the standalone footer when the preview becomes unavailable" do
    with_wallpapers do
      browser = WallpaperBrowser.new(["gold", "custom:gone"], "gold")
      box = Rect.new(1, 1, 82, 21)
      grid = MemoryBackend.new(90, 26)
      view = Screen.new(grid)
      browser.render(view, box, true)
      grid.row(box.bottom - 2).should contain("Choose")
      browser.move(1)
      browser.render(view, box, true)
      grid.row(box.bottom - 2).should_not contain("Choose")
      browser.hints.note("Extra")
      browser.move(-1)
      browser.render(view, box, true)
      grid.row(box.bottom - 2).should contain("Choose")
      grid.row(box.bottom - 2).should_not contain("Extra")
    end
  end
end

describe WallpaperBrowser do
  it "keeps a missing choice private and selects the first duplicate" do
    names = ["gold", "stars", "gold"]
    browser = WallpaperBrowser.new(names, "gold")
    browser.move(1)
    browser.choice.should eq("stars")
    WallpaperBrowser.new(names, "custom:missing")
    names.size.should eq(3)
  end
end

describe WallpaperBrowser do
  it "updates the heading after in-place list edits and resize" do
    names = ["gold", "stars"]
    browser = WallpaperBrowser.new(names, "gold")
    grid = MemoryBackend.new(90, 26)
    screen = Screen.new(grid)
    box = Rect.new(1, 1, 82, 21)
    browser.render(screen, box, false)
    grid.row(2).should contain("1/2")
    names[0] = "stars"
    names << "gold"
    browser.render(screen, box, false)
    grid.row(2).should contain("stars")
    grid.row(2).should contain("1/3")
    browser.render(screen, Rect.new(1, 1, 48, 20), false)
    grid.row(2)[0, 48].should contain("1/3")
  end
end
