require "../support/wallpapers"
require "../../src/gori/tui/custom_wallpaper"
require "../support/memory_backend"

include Gori::Tui

describe CustomWallpaper do
  it "distinguishes CRLF from a bare CR and reports a tab before other controls" do
    CustomWallpaper.parse(" A\r\n \r\n    B").as(CustomWallpaper).lines.should eq(["A", "", "   B"])
    CustomWallpaper.parse(" A\r\r\n").should eq("Use printable ASCII only")
    CustomWallpaper.parse(" A\r").should eq("Use printable ASCII only")
    CustomWallpaper.parse("\xFF\t").should eq("Replace tabs with spaces")
    CustomWallpaper.parse(" " * 512 + "\t").should eq("Line exceeds 512 columns")
  end

  it "leaves the cells under spaces untouched throughout the fade" do
    art = CustomWallpaper.parse("a b").as(CustomWallpaper)
    grid = MemoryBackend.new(5, 2)
    screen = Screen.new(grid)
    screen.text(1, 1, "XYZ", Theme.text)
    rect = Rect.new(1, 1, 3, 1)
    art.draw(screen, rect, 0)
    grid.row(1).should eq(" XYZ ")
    art.draw(screen, rect, 1)
    grid.row(1).should eq(" aYb ")
    grid.fg_at(2, 1).should eq(Theme.text)
    art.draw(screen, rect, PickerWallpaper::FADE)
    grid.row(1).should eq(" aYb ")
  end

  it "keeps indentation and blank lines within the drawing" do
    art = CustomWallpaper.parse("\uFEFF \r\n    A   \r\n\r\n  B   C \n   \n").as(CustomWallpaper)
    art.lines.should eq(["  A", "", "B   C"])
    art.width.should eq(5)
    art.height.should eq(3)
  end

  it "rejects blank drawings, controls, invalid bytes and wide characters" do
    ["", " \n \n", "\uFEFF\uFEFFa", "\t", "hi\r", "a\rb", "a\e[2J", "b\0", "\u007F", "산", "☃", "\xFF"].each do |bad|
      CustomWallpaper.parse(bad).should be_a(String)
    end
  end

  it "limits raw bytes, columns and rows before trimming" do
    max = ("x" * 255 + "\n") * 256
    CustomWallpaper.parse(max).should be_a(CustomWallpaper)
    CustomWallpaper.parse(max + " ").should eq("File exceeds 64 KiB")
    CustomWallpaper.parse("x" * 512).should be_a(CustomWallpaper)
    CustomWallpaper.parse("x" + " " * 512).should be_a(String)
    CustomWallpaper.parse("x\n" * 257).should be_a(String)
    with_wallpapers do |dir|
      File.write(File.join(dir, "big.txt"), max * 3)
      CustomWallpaper.load("custom:big").should eq("File exceeds 64 KiB")
    end
  end

  it "lists only portable regular files in order, even when a drawing is invalid" do
    with_wallpapers do |dir|
      CustomWallpaper.choices.should eq(Gori::Settings::PICKER_WALLPAPERS)
      %w[zed.txt gold.txt Bad.txt x.TXT .hidden.txt invalid.txt a-1_2.txt].each do |file|
        File.write(File.join(dir, file), file == "invalid.txt" ? "\e[2J" : file)
      end
      Dir.mkdir(File.join(dir, "sub.txt"))
      {% unless flag?(:win32) %}
        File.symlink("gold.txt", File.join(dir, "link.txt"))
        CustomWallpaper.load("custom:link").should be_a(String)
        Process.run("mkfifo", [File.join(dir, "pipe.txt")]).success?.should be_true
        CustomWallpaper.load("custom:pipe").should be_a(String)
      {% end %}
      CustomWallpaper.choices.should eq(Gori::Settings::PICKER_WALLPAPERS + %w[custom:a-1_2 custom:gold custom:invalid custom:zed])
      CustomWallpaper.load("custom:gold").as(CustomWallpaper).lines.should eq(["gold.txt"])
      CustomWallpaper.load("custom:invalid").should eq("Use printable ASCII only")
      CustomWallpaper.load("custom:bad").should be_a(String)
      CustomWallpaper.load("custom:../gold").should be_a(String)
      CustomWallpaper.load("custom:sub").should be_a(String)
    end
  end

  it "can share a single file with a second home and preserve a local namesake" do
    with_wallpapers do |source|
      File.write(File.join(source, "cat.txt"), "=^.^=")
      with_wallpapers do |dest|
        CustomWallpaper.load("custom:cat").should be_a(String)
        File.write(File.join(dest, "cat.txt"), "local")
        FileUtils.cp(File.join(source, "cat.txt"), File.join(dest, "cat-2.txt"))
        CustomWallpaper.load("custom:cat-2").as(CustomWallpaper).lines.should eq(["=^.^="])
        CustomWallpaper.load("custom:cat").as(CustomWallpaper).lines.should eq(["local"])
      end
    end
  end

  it "places the published samples whole in the advertised margins, respecting the companion" do
    samples = File.expand_path("../../docs/static/samples/wallpapers", __DIR__)
    {"coffee" => {12, 8}, "rocket" => {12, 8}, "terminal-cat" => {11, 6}, "sailboat" => {27, 12}, "moon-ridge" => {109, 8}}.each do |name, size|
      art = CustomWallpaper.parse(File.read(File.join(samples, "#{name}.txt"))).as(CustomWallpaper)
      {art.width, art.height}.should eq(size)
      [{80, 24}, {120, 36}, {160, 48}, {80, 24}].each do |w, h|
        box = ProjectPicker.card_metrics(w, h).first
        rect = art.placement(w, h, true)
        if size.first < box.x
          rect.not_nil!.right.should be < box.x
        elsif w == 160
          rect.not_nil!.y.should be >= box.bottom + ProjectPicker::DETAIL_ROWS
          rect.not_nil!.right.should be < ProjectPicker.companion_place(w, h).not_nil!.x
        else
          rect.should be_nil
          next
        end
        rect.not_nil!.bottom.should be <= h - 3
        backend = MemoryBackend.new(w, h)
        art.draw(Screen.new(backend), rect.not_nil!, 10)
        art.lines.each_with_index do |line, i|
          backend.row(rect.not_nil!.y + i)[rect.not_nil!.x, line.size].should eq(line)
        end
      end
    end
  end
end

describe CustomWallpaper, "rendering" do
  it "moves a wide drawing up just enough to clear the companion" do
    {3 => 39, 4 => 38, 5 => 37}.each do |height, y|
      art = CustomWallpaper.parse(("x" * 150 + "\n") * height).as(CustomWallpaper)
      art.placement(160, 48, true).should eq(Rect.new(5, y, 150, height))
    end
    taller = CustomWallpaper.parse(("x" * 150 + "\n") * 6).as(CustomWallpaper)
    taller.placement(160, 48, true).should be_nil
    taller.placement(160, 48, false).should eq(Rect.new(5, 38, 150, 6))
    narrower = CustomWallpaper.parse(("x" * 148 + "\n") * 8).as(CustomWallpaper)
    narrower.placement(160, 48, true).should eq(Rect.new(0, 37, 148, 8))
    CustomWallpaper.parse("x" * 161).as(CustomWallpaper).placement(160, 48, true).should be_nil
  end

  it "keeps spaces transparent and follows the current palette and fade" do
    original = Theme.active_name
    art = CustomWallpaper.parse("x x").as(CustomWallpaper)
    rect = art.placement(80, 24).not_nil!
    grid = MemoryBackend.new(80, 24)
    screen = Screen.new(grid)
    screen.cell(rect.x + 1, rect.y, '!', Theme.text)
    Theme.apply("goridark")
    art.draw(screen, rect, 0)
    grid.row(rect.y).strip.should eq("!")
    art.draw(screen, rect, 1)
    early = grid.fg_grid[rect.y][rect.x]
    art.draw(screen, rect, 10)
    dark = grid.fg_grid[rect.y][rect.x]
    early.should_not eq(dark)
    Theme.apply("goriday")
    art.draw(screen, rect, 10)
    grid.fg_grid[rect.y][rect.x].should_not eq(dark)
    grid.row(rect.y).strip.should eq("x!x")
  ensure
    Theme.apply(original) if original
  end

  it "accounts for the logo, form screens and the companion when trying the bottom" do
    art = CustomWallpaper.parse("x" * 40).as(CustomWallpaper)
    art.placement(100, 30).should_not be_nil
    art.placement(100, 31).should be_nil
    art.placement(100, 30, below: false).should be_nil
    wide = CustomWallpaper.parse(("x" * 150 + "\n") * 8).as(CustomWallpaper)
    wide.placement(160, 48, false).should_not be_nil
    wide.placement(160, 48, true).should be_nil
    wide.placement(39, 12).should be_nil
  end

  it "keeps the filename suffix at every transition in the available space" do
    value = "custom:abcdef"
    CustomWallpaper.label(value).should eq("abcdef.txt")
    ["", "f", "ef", "a…f", "a…ef", "ab…ef", "abcdef", "a…f.txt", "a…ef.txt", "ab…ef.txt", "abcdef.txt"].each_with_index do |text, cols|
      CustomWallpaper.label(value, cols).should eq(text)
    end
    CustomWallpaper.label("custom:a", 4).should eq("a")
    CustomWallpaper.label("orbit", 3).should eq("or…")
  end
end

describe CustomWallpaper do
  it "detects a one byte overflow when loading from disk" do
    with_wallpapers do |dir|
      File.write(File.join(dir, "full.txt"), "x" * (CustomWallpaper::MAX_BYTES + 1))
      CustomWallpaper.load("custom:full").should eq("File exceeds 64 KiB")
    end
  end
end

describe CustomWallpaper do
  it "counts blank rows before trimming the outer margin" do
    full = "\n" * 254 + "   x\n\n"
    CustomWallpaper.parse(full).as(CustomWallpaper).lines.should eq(["x"])
    CustomWallpaper.parse(full + "\n").should eq("More than 256 lines")
  end
end

describe CustomWallpaper do
  it "measures the longest row after the final indent is known" do
    art = CustomWallpaper.parse("    x    \n  xx\n").as(CustomWallpaper)
    art.width.should eq(3)
    art.lines.should eq(["  x", "xx"])
  end
end

describe CustomWallpaper do
  it "clips negative origins while preserving transparent spaces" do
    art = CustomWallpaper.parse("01234\nabcd\nA\nX  YZ").as(CustomWallpaper)
    grid = MemoryBackend.new(2, 3)
    screen = Screen.new(grid)
    screen.text(0, 2, "!!", Theme.text)
    art.draw(screen, Rect.new(-2, -1, 5, 4), 8)
    (0...3).map { |i| grid.row(i) }.should eq(["cd", "  ", "!Y"])
  end
end
