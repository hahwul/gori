require "../support/settings"
require "../../src/gori/tui/frame"
require "../../src/gori/tui/chrome"
require "../support/memory_backend"

include Gori::Tui

# `Settings.tab_numbers?` (Layout, default off) paints `N:` before the first nine tabs, the
# sub-tab strip's convention — so the `1-9 jump` hint has something on screen to point at.
# The number is the tab's VISIBLE position (what `nav.posN` answers to), so a scrolled bar
# that starts at `5:History` still sends `5` there. Off, the bar is byte-identical to before.
describe "Chrome tab-bar numbers" do
  rect = Rect.new(0, 0, 260, 1) # wide enough for the numbered catalog

  it "leaves the default layout untouched" do
    plain = Chrome.menu_geometry(rect, :history).segments
    numbered_off = Chrome.menu_geometry(rect, :history, numbered: false).segments
    numbered_off.should eq(plain)
  end

  it "prefixes the first nine tabs with N: and widens each by two columns" do
    plain = Chrome.menu_geometry(rect, :history).segments
    numbered = Chrome.menu_geometry(rect, :history, numbered: true).segments
    numbered.size.should eq(plain.size)
    numbered.first(9).each_with_index do |(sym, seg), i|
      sym.should eq(plain[i][0])
      seg.w.should eq(plain[i][1].w + 2) # "N:" is two cells
    end
    numbered[9][1].w.should eq(plain[9][1].w) # the tenth carries no number — no digit reaches it
  end

  it "paints the `0:` pill in the same two tones as a numbered tab" do
    # The pill is the one chip on the row whose whole job is to teach a key, and it used to
    # paint that key in a flat `Theme.muted` — so the bar said "the number is the lesser half
    # of a label" nine times and unsaid it in the tenth position.
    backend = MemoryBackend.new(260, 1)
    Chrome.render_menu(Screen.new(backend), rect, active_tab: :history, focused: true,
      numbered: true)
    row = backend.row(0)
    x = row.index(Chrome::MORE_LABEL).not_nil!
    backend.fg_at(x, 0).should eq(Chrome.menu_number_ink)     # `0`, a step dimmer
    backend.fg_at(x + 1, 0).should eq(Chrome.menu_number_ink) # `:`, same run
    backend.fg_at(x + 2, 0).should eq(Theme.muted)            # `tabs`, the label half
  end

  it "names the whole catalog, not a count of what is off the bar" do
    # `0:+12` counted a drawer of leftovers. `0` opens the whole catalog, the nine on the bar
    # included, so the pill says what the key does rather than how many tabs are behind it —
    # and it no longer disappears when that count is zero.
    Chrome::MORE_LABEL.should eq("0:Tabs") # capitalised like the tabs it opens
  end

  it "drops to one bold ink once the pill holds focus" do
    # A dimmed run inside the solid gold fill would read the number as secondary on the one
    # chip the operator is standing on — the active tab does not split either.
    backend = MemoryBackend.new(260, 1)
    Chrome.render_menu(Screen.new(backend), rect, active_tab: :history, focused: true,
      numbered: true, more_focused: true)
    row = backend.row(0)
    x = row.index(Chrome::MORE_LABEL).not_nil!
    ink = Theme.ink_on(Theme.focus_gold)
    backend.fg_at(x, 0).should eq(ink)
    backend.fg_at(x + 2, 0).should eq(ink)
  end

  it "paints the number on the bar and dims it beside the name" do
    backend = MemoryBackend.new(260, 1)
    tabs = Chrome.visible_tabs([] of {String, Bool})
    Chrome.render_menu(Screen.new(backend), rect, active_tab: :history, focused: true,
      tabs: tabs, numbered: true)
    row = backend.row(0)
    row.should_not contain("Activity")
    row.should contain("1:Project")
    row.should contain("3:History")
    x = row.index("2:Target").not_nil!
    backend.fg_at(x, 0).should eq(Chrome.menu_number_ink) # the digit, a step dimmer
    backend.fg_at(x + 2, 0).should eq(Theme.muted)        # the name
  end
end

# #1376: at 80 columns tabs 6-9 fell off the bar and left a blank run before `0:Tabs`, with
# nothing to say more were there. `›` after the last drawn tab mirrors the `‹` before the first.
describe "Chrome.render_menu overflow" do
  it "marks tabs hidden past the right end of a narrow bar" do
    backend = MemoryBackend.new(80, 1)
    Chrome.render_menu(Screen.new(backend), Rect.new(2, 0, 76, 1), active_tab: :history,
      focused: false, numbered: true)
    row = backend.row(0)
    row.should contain(Chrome::MORE_LABEL)
    marker = row.index('›').not_nil!
    marker.should be < row.index(Chrome::MORE_LABEL).not_nil!
    row[marker - 1].should eq(' ')
  end

  it "draws no marker when every tab fits" do
    backend = MemoryBackend.new(260, 1)
    Chrome.render_menu(Screen.new(backend), Rect.new(0, 0, 260, 1), active_tab: :history,
      focused: false, numbered: true)
    backend.row(0).should_not contain('›')
  end
end
