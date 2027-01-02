require "../support/settings"
require "../../src/gori/tui/frame"
require "../support/memory_backend"

include Gori::Tui

describe Gori::Tui::Frame do
  it "can draw the same thumb as a line without changing the default solid gauge" do
    backend = MemoryBackend.new(6, 4)
    screen = Screen.new(backend)
    Frame.scroll_gauge(screen, Rect.new(0, 0, 2, 4), 8, 0, true)
    Frame.scroll_gauge(screen, Rect.new(3, 0, 2, 4), 8, 0, true, solid: false)
    backend.grid[0][5].should eq('┃')
    backend.fg_at(5, 0).should eq(Theme.focus_gold)
    backend.bg_at(5, 0).should eq(Theme.bg)
    backend.bg_at(2, 0).should eq(Theme.focus_gold)
  end

  it "keeps a narrow option row inside its border with or without a fixed value column" do
    [nil, 9].each do |value_x|
      (0..24).each do |width|
        backend = MemoryBackend.new(32, 1)
        right = 3 + width
        screen = Screen.new(backend)
        stop = Frame.option_cycle(screen, 3, 0, right, Theme.panel, "표시 방식:", ["한글", "English"], 0, true, value_x)
        stop.should be <= right
        backend.row(0)[right..].strip.should be_empty
        backend.cont_grid[0][right].should be_false
        backend.row(0).should contain("한") if width >= 12
      end
    end
  end

  it "keeps the complete cue when a short value fits exactly" do
    backend = MemoryBackend.new(16, 1)
    Frame.option_cycle(Screen.new(backend), 0, 0, 8, Theme.panel, "N:", ["1", "2"], 0, true)
    backend.row(0).rstrip.should eq("N: 1 ‹/›")
  end

  it "leaves the border intact when a selected row has no interior" do
    backend = MemoryBackend.new(12, 5)
    screen = Screen.new(backend)
    box = Rect.new(1, 1, 8, 3)
    Frame.card(screen, box)
    [0, 1, 3, 4].each { |y| Frame.row_band(screen, box, y, true) }
    Frame.row_band(screen, Rect.new(1, 1, 2, 3), 2, true)
    backend.row(1).strip.should eq("╭──────╮")
    backend.row(2).strip.should eq("│      │")
    backend.row(3).strip.should eq("╰──────╯")
    backend.row(4).strip.should be_empty
  end

  it "drops the theme swatch before it can overwrite a label or the gauge column" do
    (1..22).each do |width|
      backend = MemoryBackend.new(36, 1)
      Frame.theme_row(Screen.new(backend), 8, 0, width, Theme.active_name, true, gauge_col: true)
      row = backend.row(0)
      row[0, 8].strip.should be_empty
      row[8 + width - 1..].strip.should be_empty
      row.should contain("█████") if width >= 14
      row.should_not contain("█") if width < 14
    end
  end

  it "keeps breadcrumb separators tied to the available fields" do
    Frame::Crumb.new("Notes", "").text.should eq(" ‹ Notes ")
    Frame::Crumb.new("Notes", "", "3/4").text.should eq(" ‹ Notes · 3/4 ")
    Frame::Crumb.new("Notes", "한글").text.should eq(" ‹ Notes · 한글 ")
  end

  it "keeps the badge whole and outside the back button on a narrow border" do
    b = MemoryBackend.new(40, 2)
    inner = Rect.new(1, 1, 38, 1)
    crumb = Frame::Crumb.new("HISTORY", "GET /", "4999/5000", "Flow ID 12345678")
    Frame.crumb(Screen.new(b), inner, crumb)
    b.row(0).should contain("‹ HISTORY · Flow ID 12345678 · GET")
    x = b.row(0).index("Flow ID").not_nil!
    b.fg_at(x, 0).should eq(Theme.focus_gold)
    Frame.crumb_hit_rect(inner, crumb).not_nil!.right.should be <= x
  end

  it "omits a badge that cannot fit even without a position" do
    b = MemoryBackend.new(24, 2)
    crumb = Frame::Crumb.new("HISTORY", "", "1/2", "Flow ID 12345678")
    Frame.crumb(Screen.new(b), Rect.new(1, 1, 22, 1), crumb)
    b.row(0).strip.should eq("‹ HISTORY · 1/2")
  end

  it "clamps breadcrumb geometry even when a wide glyph straddles the edge" do
    inner = Rect.new(1, 2, 12, 1)
    crumb = Frame::Crumb.new("한" * 1000, "한글")
    Frame.crumb_rect(inner, crumb).should eq(Rect.new(2, 1, 10, 1))
    Frame.crumb_hit_rect(inner, crumb).should eq(Frame.crumb_rect(inner, crumb))
  end

  it "falls back to the selected value on a one-column option overflow" do
    b = MemoryBackend.new(10, 2)
    s = Screen.new(b)
    opts = ["A", "한"]
    Frame.option_cycle(s, 0, 0, 7, Theme.bg, "", opts, 0, false, 0).should eq(7)
    Frame.option_cycle(s, 0, 1, 6, Theme.bg, "", opts, 0, false, 0).should eq(1)
    b.row(1).should eq("A         ")
  end

  it "matches padded badge edges and clicks across an omitted badge" do
    badges = [{:one, "OK"}, {:skip, "a" * 40}, {:two, "한"}]
    Frame.right_badge_edge(10, 2, badges).should eq(2)
    Frame.right_badge_hit(2, 0, 0, 10, 2, badges).should eq(:two)
    Frame.right_badge_hit(6, 0, 0, 10, 2, badges).should eq(:one)
    Frame.right_badge_hit(10, 0, 0, 10, 2, badges).should be_nil
  end

  it "clips card borders without moving offscreen corners into view" do
    b = MemoryBackend.new(5, 2)
    Frame.card(Screen.new(b), Rect.new(-4, -1000, 9, 1002))
    b.row(0).should eq("    │")
    b.row(1).should eq("────╯")
  end
end

describe Gori::Tui::Frame do
  it "preserves the selection bar and colors on prefilled card rows" do
    box = Rect.new(1, 1, 24, 6)
    plain, fresh = MemoryBackend.new(27, 9), MemoryBackend.new(27, 9)
    {plain, fresh}.each_with_index do |b, i|
      screen = Screen.new(b)
      screen.text(0, 2, "가나다라마바사", Theme.accent, Theme.bg)
      Frame.card(screen, box)
      Frame.row_band(screen, box, 2, false, prefilled: i == 1)
      Frame.row_band(screen, box, 3, true, prefilled: i == 1)
    end
    fresh.cluster_grid.should eq(plain.cluster_grid)
    fresh.fg_grid.should eq(plain.fg_grid)
    fresh.bg_grid.should eq(plain.bg_grid)
    fresh.cont_grid.should eq(plain.cont_grid)
  end
end

describe Frame do
  it "draws both sides of a two-column card over wide cells" do
    backend = MemoryBackend.new(8, 4)
    view = Screen.new(backend)
    4.times { |y| view.text(0, y, "한글한글", Theme.text) }
    Frame.card(view, Rect.new(1, 0, 2, 4))
    backend.row(0)[0, 4].should eq(" ╭╮ ")
    backend.row(1)[0, 4].should eq(" ││ ")
    backend.row(3)[0, 4].should eq(" ╰╯ ")
    backend.cont_grid.all?(&.[0, 4].none?).should be_true
  end

  it "clips the thumb and both rails without changing the scroll hit area" do
    backend = MemoryBackend.new(12, 6)
    view = Screen.new(backend)
    rect = Rect.new(1, -2, 9, 10)
    [0, 11, 30, 80].each do |top|
      track = Frame.scroll_gauge(view, rect, 40, top, true).not_nil!
      6.times do |y|
        backend.row(y)[10].should eq(track.thumb?(y) ? '┃' : '│')
        track.hit?(10, y).should be_true
      end
    end
  end
end
