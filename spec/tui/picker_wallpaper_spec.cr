require "../support/settings"
require "../../src/gori/tui/brand"
require "../../src/gori/tui/project_picker"
require "../support/memory_backend"

include Gori::Tui

private def wallpaper_frame(art : PickerWallpaper, w = 160, h = 48, frame = ProjectPicker::ART_ANIM_DONE)
  backend = MemoryBackend.new(w, h)
  art.draw(Screen.new(backend), frame)
  backend
end

describe Gori::Tui::PickerWallpaper do
  it "scales every scene around the picker and keeps the footer clear" do
    Gori::Settings::PICKER_SCENES.each_key do |name|
      art = PickerWallpaper.new(ascii: false, name: name)
      [{80, 24}, {120, 36}, {160, 48}, {193, 57}, {69, 18}].each do |w, h|
        grid = wallpaper_frame(art, w, h)
        box, _ = ProjectPicker.card_metrics(w, h)
        (box.bottom + ProjectPicker::DETAIL_ROWS).times do |y|
          grid.row(y)[box.x, box.w].strip.should be_empty
        end
        (h - 3...h).each { |y| grid.row(y).strip.should be_empty }
        grid.grid.any? { |row| row.first(box.x).any? { |c| c != ' ' } }.should be_true
        grid.grid.any? { |row| row.last(box.x).any? { |c| c != ' ' } }.should be_true
      end
      wallpaper_frame(art, 40, 20).grid.flatten.uniq!.should eq([' '])
      ascii = wallpaper_frame(PickerWallpaper.new(ascii: true, name: name))
      ascii.grid.flatten.all? { |c| ' ' <= c <= '~' }.should be_true
      ascii.grid.flatten.uniq!.size.should be > 2
    end
  end

  it "recolours cached scenes on a light theme and fades them in once" do
    saved = Theme.active_name
    Theme.apply("goridark")
    art = PickerWallpaper.new(name: "aurora")
    dark = wallpaper_frame(art)
    wallpaper_frame(art, frame: 1).fg_grid.should_not eq(dark.fg_grid)
    wallpaper_frame(art, frame: 100).fg_grid.should eq(dark.fg_grid)
    Theme.apply("goriday")
    light = wallpaper_frame(art)
    light.grid.should eq(dark.grid)
    light.fg_grid.should_not eq(dark.fg_grid)
  ensure
    Theme.apply(saved) if saved
  end

  it "protects the hero, card, details and footer as the terminal resizes" do
    art = PickerWallpaper.new(ascii: false)
    [{80, 24}, {120, 36}, {160, 48}, {192, 56}, {69, 18}, {101, 31}, {80, 24}].each do |w, h|
      grid = wallpaper_frame(art, w, h)
      box, _ = ProjectPicker.card_metrics(w, h)
      (box.bottom + ProjectPicker::DETAIL_ROWS).times do |y|
        grid.row(y)[box.x, box.w].strip.should be_empty
      end
      (h - 3...h).each { |y| grid.row(y).strip.should be_empty }
      grid.row(h - 5).strip.should_not be_empty
      grid.grid.flatten.uniq!.each { |c| Screen.draw_width(c.to_s).should eq(1) }
    end
    wallpaper_frame(art, 40, 20).grid.flatten.uniq!.should eq([' '])
  end

  it "places two discs above five distinct summits with the tallest in the middle" do
    grid = wallpaper_frame(PickerWallpaper.new(ascii: false))
    grid.row(10)[0, 55].strip.should_not be_empty
    grid.row(10)[105, 55].strip.should_not be_empty

    # Read the skyline from the painted cells. The low points between
    # neighbouring summits must fall below both of them.
    skyline = (0...160).map do |x|
      (24..43).find { |y| grid.grid[y][x] != ' ' }.not_nil!
    end
    summits = [19, 45, 80, 114, 140].map { |x| skyline[x] }
    [30, 61, 98, 129].each_with_index do |x, i|
      skyline[x].should be > {summits[i], summits[i + 1]}.max
    end
    summits[2].should be < {summits[1], summits[3]}.min
  end

  it "fades in once, then holds still until the palette changes" do
    saved = Theme.active_name
    begin
      Theme.apply("goridark")
      art = PickerWallpaper.new
      wallpaper_frame(art, frame: 0).grid.flatten.uniq!.should eq([' '])
      early = wallpaper_frame(art, frame: 1)
      dark = wallpaper_frame(art)
      early.grid.should eq(dark.grid)
      early.fg_grid.should_not eq(dark.fg_grid)
      wallpaper_frame(art, frame: 100).fg_grid.should eq(dark.fg_grid)
      Theme.apply("goriday")
      light = wallpaper_frame(art)
      light.grid.should eq(dark.grid)
      light.fg_grid.should_not eq(dark.fg_grid)
      light.bg_at(80, 43).should eq(Theme.bg)
    ensure
      Theme.apply(saved)
    end
  end

  it "uses a printable density ramp on ASCII consoles" do
    grid = wallpaper_frame(PickerWallpaper.new(ascii: true))
    grid.grid.flatten.uniq!.size.should be > 2
    grid.grid.flatten.all? { |c| ' ' <= c <= '~' }.should be_true
  end

  it "preserves the original dot masks and dark-theme colours at native preview size" do
    saved = Theme.active_name
    Theme.apply("goridark")
    w, h = PickerWallpaper::COLS, PickerWallpaper::ROWS
    area = Rect.new(2, 1, w, h)
    PickerWallpaper::SCENES.each do |name, data|
      grid = MemoryBackend.new(w + 4, h + 2)
      art = PickerWallpaper.new(ascii: false, name: name)
      art.draw(Screen.new(grid), PickerWallpaper::FADE, preview: area)
      (w * h).times do |i|
        offset = 4 * i
        mask = data.byte_at(offset)
        r, g, b = data.byte_at(offset + 1), data.byte_at(offset + 2), data.byte_at(offset + 3)
        x, y = area.x + i % w, area.y + i // w
        if mask.zero? || {r, g, b}.max < 17
          grid.grid[y][x].should eq(' ')
        else
          grid.grid[y][x].should eq((0x2800 + mask).chr)
          grid.fg_grid[y][x].should eq(Color.rgb(r, g, b))
        end
      end
    end
  ensure
    Theme.apply(saved) if saved
  end

  it "keeps the same dots through a thumbnail resize, a palette change and a return to full size" do
    saved = Theme.active_name
    [true, false].each do |ascii|
      art = PickerWallpaper.new(ascii: ascii, name: "aurora")
      Theme.apply("goridark")
      original = wallpaper_frame(art)
      tiny = MemoryBackend.new(20, 9)
      art.draw(Screen.new(tiny), 3, preview: Rect.new(-3, -1, 31, 14))
      Theme.apply("goriday")
      fresh = PickerWallpaper.new(ascii: ascii, name: "aurora")
      bright = wallpaper_frame(art)
      bright.grid.should eq(original.grid)
      bright.fg_grid.should eq(wallpaper_frame(fresh).fg_grid)
      Theme.apply("goridark")
      wallpaper_frame(art).fg_grid.should eq(original.fg_grid)
    end
  ensure
    Theme.apply(saved) if saved
  end

  it "restores the small thumbnail exactly after showing a large scene" do
    art = PickerWallpaper.new(name: "aurora")
    screen = Screen.new(MemoryBackend.new(20, 10))
    art.draw(screen, 8, preview: Rect.new(0, 0, 320, 90))
    small = Rect.new(0, 0, 20, 10)
    left, right = MemoryBackend.new(20, 10), MemoryBackend.new(20, 10)
    art.draw(Screen.new(left), 8, preview: small)
    PickerWallpaper.new(name: "aurora").draw(Screen.new(right), 8, preview: small)
    left.grid.should eq(right.grid)
    left.fg_grid.should eq(right.fg_grid)
  end
end

describe Gori::Tui::PickerWallpaper do
  it "moves a cached thumbnail without recomputing its origin" do
    art = PickerWallpaper.new(name: "plum")
    first = MemoryBackend.new(32, 13)
    last = MemoryBackend.new(36, 16)
    art.draw(Screen.new(first), 8, preview: Rect.new(0, 0, 32, 13))
    art.draw(Screen.new(last), 8, preview: Rect.new(3, 2, 32, 13))
    13.times do |y|
      last.grid[y + 2][3, 32].should eq(first.grid[y])
      last.fg_grid[y + 2][3, 32].should eq(first.fg_grid[y])
    end
  end
end
