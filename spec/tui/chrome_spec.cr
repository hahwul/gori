require "../support/settings"
require "../../src/gori/tui/frame"
require "../../src/gori/tui/chrome"
require "../support/memory_backend"

include Gori::Tui

describe Gori::Tui::Chrome do
  it "underlines only the visible active hit box when focus moves to 0:Tabs" do
    backend = MemoryBackend.new(80, 2)
    menu = Rect.new(2, 0, 76, 1)
    rule = Rect.new(2, 1, 76, 1)
    screen = Screen.new(backend)
    # Repaint over the previous underline, then scroll to the last tab.
    Chrome.render_menu(screen, menu, active_tab: :project, focused: true, divider: rule)
    Chrome.render_menu(screen, menu, active_tab: :help, focused: false, numbered: true,
      more_focused: true, divider: rule)
    geo = Chrome.menu_geometry(menu, :help, numbered: true)
    active = geo.segments.find! { |(sym, _)| sym == :help }[1]
    backend.row(menu.y).should contain("‹")
    backend.bg_at(geo.more.not_nil!.x, menu.y).should eq(Theme.focus_gold)
    (rule.x...rule.right).each do |x|
      selected = active.contains?(x, menu.y)
      backend.grid[rule.y][x].should eq(selected ? '━' : '─')
      backend.fg_at(x, rule.y).should eq(selected ? Theme.focus_gold : Theme.border)
    end
  end

  it "keeps the horizontal tint and uses only ink for sidebar selections on both themes" do
    previous = Theme.active_name
    begin
      {"goridark", "goriday"}.each do |name|
        Theme.apply(name)
        backend = MemoryBackend.new(24, 2)
        screen = Screen.new(backend)
        Chrome.render_tab_strip(screen, Rect.new(0, 0, 24, 1), ["1:Sample"], 0, false)
        Chrome.render_sidebar_row(screen, Rect.new(0, 1, 24, 1), "1:Sample", true, false, false)
        tint = backend.bg_at(2, 0)
        tint.should eq(Theme.blend(Theme.focus_gold, Theme.bg, Chrome::SUBTAB_DIM_GOLD))
        (Theme.luma(backend.fg_at(2, 0)) - Theme.luma(tint)).abs.should be > 0.5
        backend.bg_at(5, 1).should eq(Theme.bg)
        backend.fg_at(5, 1).should eq(Theme.text_bright)
        backend.grid[1][1].should eq('┃')
        backend.fg_at(1, 1).should eq(Theme.text_bright)
      end
    ensure
      Theme.apply(previous)
    end
  end

  it "keeps selection, tags and right-aligned status legible in the sidebar" do
    backend = MemoryBackend.new(28, 2)
    screen = Screen.new(backend)
    label = "2:이름 #ui#{Chrome::CHIP_STATUS_SEP}200"
    2.times do |y|
      row = Rect.new(1, y, 26, 1)
      screen.fill(row, Theme.bg)
      Chrome.render_sidebar_row(screen, row, label, y == 0, true, true)
      backend.grid[y][1].should eq(Chrome::MARK)
      backend.grid[y][2].should eq(y == 0 ? '┃' : '│')
      backend.fg_at(6, y).should eq(y == 0 ? Theme.focus_gold : Theme.text)
      backend.fg_at(11, y).should eq(Theme.syn_header)
      backend.row(y)[23, 3].should eq("200")
      backend.fg_at(23, y).should eq(Theme.green)
      (row.x...row.right).each do |x|
        backend.bg_at(x, y).should eq(Theme.bg) unless backend.cont_grid[y][x]
      end
    end
  end

  it "avoids a bare tag ellipsis at the minimum sidebar width" do
    backend = MemoryBackend.new(20, 2)
    screen = Screen.new(backend)
    {"Profile", "Me"}.each_with_index do |name, y|
      Chrome.render_sidebar_row(screen, Rect.new(0, y, 19, 1), "1:#{name} #app#{Chrome::CHIP_STATUS_SEP}200", true, true, false)
    end
    backend.row(0).should contain("1:Profile   200")
    backend.row(1).should contain("1:Me #app   200")
  end

  it "gives the name the extra columns when a wide tag would show only its hash" do
    backend = MemoryBackend.new(23, 1)
    row = Rect.new(0, 0, 22, 1)
    Chrome.render_sidebar_row(Screen.new(backend), row, "1:Preferences #화면#{Chrome::CHIP_STATUS_SEP}200", true, true, false)
    backend.row(0).should contain("1:Preferences  200")
  end

  it "keeps the title when a literal separator looks like a status wider than the row" do
    backend = MemoryBackend.new(20, 1)
    row = Rect.new(0, 0, 19, 1)
    Chrome.render_sidebar_row(Screen.new(backend), row, "1:Notes␠this-is-a-long-title", true, true, false)
    backend.row(0).should contain("1:Notes␠this-i…")
    backend.grid[0][19].should eq(' ')
  end

  it "keeps a long active menu label visible and clickable beside the Tabs button" do
    tabs = [{:one, "First"}, {:two, "한글" * 24}, {:three, "Third"}]
    (36..100).each do |width|
      backend = MemoryBackend.new(110, 1)
      rect = Rect.new(2, 0, width, 1)
      geo = Chrome.menu_geometry(rect, :two, tabs: tabs)
      Chrome.render_menu(Screen.new(backend), rect, active_tab: :two, focused: true, tabs: tabs)
      active = geo.segments.find! { |(sym, _)| sym == :two }[1]
      active.right.should be <= geo.more.not_nil!.x
      backend.row(0)[active.x, active.w].should contain("한 글")
      backend.row(0)[active.x, active.w].should contain("…")
      backend.bg_at(active.right - 1, 0).should eq(Theme.focus_gold)
      backend.row(0).should contain(Chrome::MORE_LABEL)
    end
  end

  it "keeps the last pad inside a menu too narrow for the Tabs button" do
    rect = Rect.new(2, 0, 5, 1)
    backend = MemoryBackend.new(10, 1)
    tabs = [{:one, "abc"}]
    Chrome.render_menu(Screen.new(backend), rect, active_tab: :one, focused: true, tabs: tabs)
    backend.bg_at(rect.right, 0).should eq(Color.default)
    Chrome.menu_geometry(rect, :one, tabs: tabs).segments.first[1].right.should eq(rect.right)
  end

  it "keeps the inactive tab index and name aligned across a combining mark" do
    backend = MemoryBackend.new(40, 1)
    tabs = [{:one, "\u0301name"}, {:two, "next"}]
    Chrome.render_menu(Screen.new(backend), Rect.new(0, 0, 40, 1),
      active_tab: :two, focused: true, numbered: true, tabs: tabs)
    backend.cluster_row(0).should contain("1:\u0301name")
  end

  it "keeps the active sub-tab after an empty label in the strip" do
    rect = Rect.new(1, 0, 32, 1)
    labels = ["", "둘"]
    chips = Chrome.strip_segments(rect, labels, 1)
    chips.map(&.first).should eq([0, 1])
    backend = MemoryBackend.new(36, 1)
    Chrome.render_tab_strip(Screen.new(backend), rect, labels, 1, true)
    backend.row(0)[chips.last[1].x + 1].should eq('둘')
  end

  it "does not detach combining marks at a sub-tab index colour change" do
    backend = MemoryBackend.new(32, 1)
    labels = ["1:\u0301name", "2:active"]
    Chrome.render_tab_strip(Screen.new(backend), Rect.new(0, 0, 32, 1), labels, 1, true)
    backend.cluster_row(0).should contain(labels.first)
  end

  it "matches sticky scrolling across distant jumps and resizes" do
    rng = Random.new(673)
    300.times do
      widths = Array.new(rng.rand(1..50)) { rng.rand(1..25) }
      active = rng.rand(widths.size)
      room = rng.rand(0..200)
      prev = rng.rand(0..60)
      gap = rng.rand(0..3)
      first = prev.clamp(0, active)
      while first < active && widths[first..active].sum + (active - first) * gap > room
        first += 1
      end
      while first > 0 && widths[(first - 1)..].sum + (widths.size - first) * gap <= room
        first -= 1
      end
      Chrome.scroll_start(widths, active, room, prev, gap).should eq(first)
    end
    Chrome.scroll_start(Array.new(50_000, 20), 49_999, 41).should eq(49_998)
  end

  it "keeps absolute tab indices when filtered names are wider than the strip" do
    labels = ["한" * 1000, "2:Plan", "a" * 2000, "4:Notes"]
    rect = Rect.new(0, 0, 24, 1)
    Chrome.strip_segments(rect, labels, 3, 0, Set{0, 2}).map(&.first).should eq([1, 3])
    Chrome.strip_segments(rect, labels, 0, 0, Set{0, 1, 2, 3}).should be_empty
    Chrome.strip_segments(rect, labels, 3, 0, Set(Int32).new).should eq(Chrome.strip_segments(rect, labels, 3))
  end

  it "keeps the final active tab reachable when minimum chip widths overflow" do
    labels = Array.new(500) { |i| "#{i + 1}:" + "x" * 35 }
    segs = Chrome.strip_segments(Rect.new(0, 0, 26, 1), labels, 499)
    segs.map(&.first).should eq([499])
    segs.first[1].w.should eq(22)
  end

  it "fits a shared name budget while preserving both tag suffixes" do
    labels = ["1:" + "a" * 35 + " #x", "2:" + "b" * 35 + " #y"]
    b = MemoryBackend.new(60, 1)
    Chrome.render_tab_strip(Screen.new(b), Rect.new(0, 0, 60, 1), labels, 0, true)
    b.row(0).should contain("1:" + "a" * 20 + "… #x")
    b.row(0).should contain("2:" + "b" * 20 + "… #y")
  end

  it "packs a window near the end of a long mixed-width strip" do
    labels = Array.new(1000, "메모" * 20)
    rect = Rect.new(0, 0, 54, 1)
    segs = Chrome.strip_segments(rect, labels, 998)
    segs.map(&.first).should eq([997, 998])
    segs.map(&.[1].w).should eq([17, 17])
  end

  it "recognizes ASCII number prefixes independently of Unicode names and tags" do
    Chrome.chip_zones("123:한글 #a").should eq({4, 6})
    Chrome.chip_zones("２:한글").should eq({0, 4})
    Chrome.chip_zones("123").should eq({0, 3})
    Chrome.chip_zones("").should eq({0, 0})
  end
end
