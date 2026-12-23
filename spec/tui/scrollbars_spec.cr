require "../support/settings"
require "../../src/gori/bindings"
require "../../src/gori/tui/read_pane"
require "../../src/gori/tui/text_read_state"
require "../support/memory_backend"

include Gori::Tui

describe Gori::Tui::Scrollbars do
  it "keeps the grabbed cell anchored even on a long track, including an exact return" do
    bars = Scrollbars.new
    b = MemoryBackend.new(32, 20)
    screen = Screen.new(b)
    screen.scrollbars = bars
    body = Rect.new(3, 2, 20, 10)
    positions = [] of Int32
    Frame.scroll_gauge(screen, body, 1010, 251, false) { |pos| positions << pos.top }
    b.bg_grid[5][23].should eq(Theme.muted)
    bars.press(22, 5) { fail "thumb should not click" }.should be_true
    bars.drag(5).should be_true
    positions.should be_empty
    bars.clear
    Frame.scroll_gauge(screen, body, 1010, 251, false) { |pos| positions << pos.top }
    b.bg_grid[5][23].should eq(Theme.accent)
    bars.drag(6)
    bars.drag(5)
    bars.drag(-8)
    bars.drag(35)
    positions.should eq([375, 251, 0, 1000])
    bars.cancel
    bars.drag(4).should be_false
  end

  it "keeps the existing list click separate from dragging and from its neighbour" do
    bars = Scrollbars.new
    screen = Screen.new(MemoryBackend.new(60, 20))
    screen.scrollbars = bars
    left = Rect.new(1, 1, 20, 8)
    clicks = [] of Int32
    rows = [] of Int32
    Frame.scroll_gauge(screen, left, 100, 0, true, native_click: true) { |pos| rows << pos.row }
    bars.press(20, 8) { |x| clicks << x }.should be_true
    bars.drag(1).should be_false
    bars.press(22, 8) { fail "adjacent pane" }.should be_false
    bars.press(21, 0) { fail "header" }.should be_false
    bars.press(21, 1) { fail "thumb" }.should be_true
    bars.drag(8)
    rows.should eq([99])
    clicks.should eq([21])
    bars.clear
    Frame.scroll_gauge(screen, Rect.new(22, 1, 20, 8), 100, 0, true) { fail "different pane" }
    bars.drag(1).should be_true
    bars.grabbed?(left).should be_false
  end

  it "keeps a real editor and a read pane independent, without starting text selection" do
    bars = Scrollbars.new
    screen = Screen.new(MemoryBackend.new(60, 20))
    screen.scrollbars = bars
    editor = TextArea.new((1..40).to_a.join('\n'))
    pane = ReadPane.new
    pane.source(Array.new(80) { |i| "line #{i}" })
    editor.render(screen, Rect.new(1, 1, 20, 8), cursor: false, gauge: true)
    pane.render(screen, Rect.new(22, 1, 20, 8), true)
    bars.press(20, 2) { fail "editor thumb" }
    bars.drag(8)
    editor.scroll.should eq(32)
    editor.selection?.should be_false
    pane.scroll.should eq(0)
    bars.press(41, 8) { fail "read pane track" }
    pane.scroll.should eq(72)
    pane.selection?.should be_false
    editor.scroll.should eq(32)
  end

  it "does not stretch an existing READ selection when scrolling pushes the caret out" do
    bars = Scrollbars.new
    screen = Screen.new(MemoryBackend.new(60, 20))
    screen.scrollbars = bars
    editor = TextArea.new((1..40).to_a.join('\n'))
    pane = ReadPane.new
    pane.source(Array.new(40, "abc"))
    read = TextReadState.new
    read.move(editor, 1, 0, selecting: true)
    pane.move(1, 0, selecting: true)
    editor.render(screen, Rect.new(1, 1, 20, 8), cursor: false, gauge: true)
    pane.render(screen, Rect.new(22, 1, 20, 8), true)
    edits = editor.edits
    bars.press(21, 1) { fail "editor thumb" }
    read.selection?(editor).should be_true
    bars.drag(8)
    read.selection?(editor).should be_false
    editor.edits.should eq(edits)
    pane.selection?.should be_true
    bars.press(41, 8) { fail "read pane track" }
    pane.selection?.should be_false
  end

  it "extends a drag that began in READ text across the border without seeking" do
    screen = Screen.new(MemoryBackend.new(32, 12))
    editor = TextArea.new((1..40).to_a.join('\n'))
    body = Rect.new(1, 1, 20, 8)
    read = TextReadState.new
    editor.render(screen, body, cursor: false, gauge: true)
    read.click(editor, body, 2, 1)
    read.click(editor, body, body.right, 8, selecting: true)
    editor.scroll.should eq(0)
    editor.cy.should eq(7)
    read.selection?(editor).should be_true
  end

  it "keeps a drag within the latest content bounds as the list grows or shrinks" do
    bars = Scrollbars.new
    screen = Screen.new(MemoryBackend.new(20, 10))
    screen.scrollbars = bars
    body = Rect.new(0, 0, 12, 8)
    positions = [] of Int32
    Frame.scroll_gauge(screen, body, 50, 0, true) { fail "stale target" }
    bars.press(12, 0) { fail "thumb" }
    [100, 9, 8].each_with_index do |total, i|
      bars.clear
      Frame.scroll_gauge(screen, body, total, 0, true) { |pos| positions << pos.top }
      bars.drag(8 + i)
    end
    positions.should eq([92, 1])
    bars.grabbed?(body).should be_false
  end

  it "uses the new thumb travel when a nearly fitting list grows during a drag" do
    bars = Scrollbars.new
    screen = Screen.new(MemoryBackend.new(20, 10))
    screen.scrollbars = bars
    body = Rect.new(0, 1, 12, 8)
    Frame.scroll_gauge(screen, body, 9, 0, true) { fail "stale target" }
    bars.press(12, 1) { fail "thumb" }
    bars.clear
    top = 0
    Frame.scroll_gauge(screen, body, 104, 0, true) { |pos| top = pos.top }
    bars.drag(2)
    top.should eq(16) # one of six cells of travel, not the old single step
    bars.drag(7)
    top.should eq(96)
  end

  it "keeps centred and bottom-aligned lists under the pointer after redraw" do
    body = Rect.new(0, 1, 12, 8)
    track = Scrollbars::Track.for(body, 12).not_nil!
    [4, 7].each do |anchor|
      (0..3).each do |delta|
        pos = track.drag(2 + delta, 2, track)
        selected = pos.anchored_row(anchor)
        top = (selected - anchor).clamp(0, 4)
        Scrollbars::Track.for(body, 12, top).not_nil!.offset.should eq(delta)
        selected.should eq(0) if delta == 0
        selected.should eq(11) if delta == 3
      end
      track.click(7).anchored_row(anchor).should eq(track.click(7).row)
    end
  end

  it "seeks over wrapped lines without walking the distance as visual rows" do
    bars = Scrollbars.new
    screen = Screen.new(MemoryBackend.new(22, 8))
    screen.scrollbars = bars
    pane = ReadPane.new(wrap: true)
    pane.source(Array.new(60, "word " * 40))
    pane.render(screen, Rect.new(0, 0, 20, 8), true)
    bars.press(20, 7) { fail "track" }
    pane.scroll.should eq(59)
    pane.scroll_sub.should be > 0
  end

  it "leaves fitting content alone and reaches both ends of a two-row viewport" do
    bars = Scrollbars.new
    screen = Screen.new(MemoryBackend.new(20, 10))
    screen.scrollbars = bars
    r = Rect.new(0, 0, 12, 2)
    Frame.scroll_gauge(screen, r, 2, 0, true) { fail "no overflow" }
    bars.press(11, 1) { fail "no overflow" }.should be_false
    last = 0
    Frame.scroll_gauge(screen, r, Int32::MAX, 0, true) { |pos| last = pos.top }
    bars.press(12, 0) { fail "thumb" }
    bars.drag(1)
    last.should eq(Int32::MAX - 2)
    bars.drag(0)
    last.should eq(0)
  end
end
