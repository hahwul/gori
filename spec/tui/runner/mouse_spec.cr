require "../../support/tui_probes"
require "../../spec_helper"
require "../../support/memory_backend"

include Gori::Tui

private def mouse_code : String
  File.read(File.join(__DIR__, "..", "..", "..", "src", "gori", "tui", "runner", "mouse.cr"))
    .lines.reject(&.lstrip.starts_with?('#')).join('\n')
end

# `Runner.new` owns a terminal and appears nowhere under spec/, so the press path is pinned by
# reading the source with comments stripped.
describe "Runner left press" do
  it "clears the toast's stamp with the toast, as a key does" do
    press = mouse_code[/private def press_left.*?\n  end/m].not_nil!
    press.should match(/@toast = nil\n\s*@toast_seen = nil/)
  end

  it "arms the pair swallow for a space-menu row it ran" do
    # A sticky family's card closes and reopens on a row click, and a family row descends
    # inside the same open menu: the modal layer reads the same before and after, so the row
    # click has to say so itself.
    body = mouse_code[/private def click_space_menu.*?\n  end/m].not_nil!
    arm = body.index!("@modal_pressed = true")
    arm.should be < body.index!("activate_space_entry")
  end
end

# The press path itself, with the tiers below it replaced by a script: each scripted press
# says what the screen does to the modal layer. Everything `press_left` decides — the
# double-click window, the swallow, the toast — runs as shipped.
private class PairRunner < Runner
  @clicks = 0
  @script = [] of Symbol
  getter clicks : Int32
  getter toast : String?

  def prepare : Nil
    @backend = MemoryBackend.new(80, 24)
    @overlay = OverlayKind::None
    @tabs = {} of Symbol => Gori::Tui::TabController
    @focus = :menu # off the body: an unswallowed pair falls back to a plain click
    @clicks = 0
    @script = [] of Symbol
  end

  def script(*steps : Symbol) : Nil
    @script = steps.to_a
  end

  def menu_open=(v : Bool) : Nil
    @space_menu_open = v
  end

  def press(mx : Int32 = 10, my : Int32 = 10) : Nil
    press_left(Layout.compute(80, 24), mx, my)
  end

  @discarded = false
  getter? discarded : Bool

  # Put `ov` up as the active modal, the way `Runner#open_overlay` leaves it.
  def show(ov : Overlay) : Nil
    @active_overlay = ov
    @overlay = ov.key
  end

  # Not taken, as a tab that implements no double-click answers. Stubbed rather than reached:
  # the real one types every controller's `handle_double_click`, and EvidenceController's asks
  # its Host for `evidence_open`, which FakeHost (loaded beside this file) does not have. The
  # overlay half of `dispatch_double_click` stays real.
  private def tab_double_click(layout : Layout, mx : Int32, my : Int32) : Bool
    false
  end

  # :commit closes the card the press landed on and leaves a toast (a picker row, a confirm
  # button); :open raises one (a top-bar chip); :select touches nothing modal (a list row).
  private def dispatch_click(layout : Layout, mx : Int32, my : Int32) : Nil
    @clicks += 1
    case @script.shift? || :select
    when :commit
      @space_menu_open = false
      @toast = "status set"
    when :open
      @space_menu_open = true
    when :overlay # the modal tier: the overlay answers its own click, as dispatch_overlay_click
      ov = @active_overlay.not_nil!
      if ov.handle_click(layout.body, mx, my) == :cancel
        @discarded = true
        @overlay = OverlayKind::None
      end
    end
  end
end

private class MouseButtonRunner < PairRunner
  getter events = [] of Symbol

  def feed(button : Termisu::Event::Mouse::Button, motion : Bool = false) : Nil
    handle_mouse(Termisu::Event::Mouse.new(11, 11, button, motion: motion))
  end

  private def handle_right_click(layout : Layout, mx : Int32, my : Int32) : Nil
    @events << :right
  end

  private def handle_wheel(layout : Layout, mx : Int32, my : Int32, dir : Int32) : Nil
    @events << :wheel
  end

  private def dispatch_drag(layout : Layout, mx : Int32, my : Int32) : Nil
    @events << :drag
  end

  private def finish_drag : Nil
    @events << :release
  end
end

private class WheelPickerRunner < PairRunner
  def show_picker(picker : PlainPickerOverlay) : Nil
    case picker
    when CopyPicker then @copy_picker = picker
    when SendPicker then @send_picker = picker
    else                 show(picker)
    end
  end

  def wheel(height : Int32) : Nil
    layout = Layout.compute(80, height)
    handle_wheel(layout, layout.body.x, layout.body.y, 1)
  end
end

describe "Runner wheel over a picker after a resize" do
  it "keeps hidden pickers on the same row and scrolls again when they fit" do
    pickers = {
      ChoicePicker.for_status(0),
      CopyPicker.new("COPY AS", [CopyMenu::Option.new("URL", 'u', "http://example.test"),
                                 CopyMenu::Option.new("Body", 'b', "sample")]),
      SendPicker.new("Send selection to", "sample", SendMenu.destinations),
    }
    runners = pickers.map do |picker|
      runner = WheelPickerRunner.allocate
      runner.prepare
      runner.show_picker(picker)
      full = MemoryBackend.new(80, 24)
      picker.render(Screen.new(full), Layout.compute(80, 24).body)
      picker.overlay_box(Layout.compute(80, 9).body).should be_nil
      runner
    end

    runners.each(&.wheel(9))
    pickers.map(&.selected).should eq({0, 0, 0})

    runners.each(&.wheel(24))
    pickers.map(&.selected).should eq({3, 1, 3})
  end
end

describe "Runner mouse buttons" do
  it "only activates a modal action with a left press" do
    runner = MouseButtonRunner.allocate
    runner.prepare
    runner.menu_open = true
    runner.script(:commit)
    runner.feed(:middle)
    runner.feed(:button4)
    runner.feed(:button5)
    runner.feed(:none)
    runner.feed(:right)
    runner.feed(:wheel_down)
    runner.feed(:left, motion: true)
    runner.feed(:release)
    runner.events.should eq([:right, :wheel, :drag, :release])
    runner.clicks.should eq(0)

    runner.feed(:left)
    runner.clicks.should eq(1)
    runner.toast.should eq("status set")
  end
end

describe "Runner double-click over a modal change" do
  it "swallows the press that pairs with one that committed a card, and keeps its toast" do
    r = PairRunner.allocate
    r.prepare
    r.menu_open = true
    r.script(:commit, :select)
    r.press
    r.press # same cell, inside the window: the other half of the double-click
    r.clicks.should eq(1)
    r.toast.should eq("status set")
  end

  it "swallows the press that pairs with one that opened a card" do
    r = PairRunner.allocate
    r.prepare
    r.script(:open, :commit)
    r.press
    r.press # would be click-away on the card the first press opened
    r.clicks.should eq(1)
  end

  it "leaves a double-click that changed no modal to the ordinary path" do
    r = PairRunner.allocate
    r.prepare
    r.script(:select, :select)
    r.press
    r.press
    r.clicks.should eq(2)
  end

  it "swallows only the paired press: a third press is a fresh click" do
    r = PairRunner.allocate
    r.prepare
    r.menu_open = true
    r.script(:commit, :select)
    r.press
    r.press
    r.press
    r.clicks.should eq(2)
    r.toast.should be_nil # a press the shell acted on clears the toast, as a key does
  end

  it "does not swallow a press in another cell" do
    r = PairRunner.allocate
    r.prepare
    r.menu_open = true
    r.script(:commit, :select)
    r.press(10, 10)
    r.press(11, 10)
    r.clicks.should eq(2)
  end
end

# A press OUTSIDE a card with unsaved edits asks "esc again discards" and leaves the modal
# layer as it was, so the pair swallow above does not fire: the second press reaches the
# overlay's `handle_double_click`, and the base answer (`:pass`, a miss is an ordinary click)
# would make it the click that confirms the discard — before the question could be read.
describe "Runner double-click outside a card that just asked about a discard" do
  it "does not let the pair's second press answer the question" do
    r = PairRunner.allocate
    r.prepare
    ov = TabsOverlay.new
    ov.move_selected(1) # an arrangement not saved yet
    r.show(ov)
    r.script(:overlay, :overlay)
    r.press(1, 5) # asks
    r.press(1, 5) # the pair's other half
    r.discarded?.should be_false
    ov.footer_text.should contain("Esc:Discard") # the question is still on the line
  end

  it "ignores drag and double-click on a text-field modal hidden by a resize" do
    ov = Gori::Tui::NamePromptOverlay.new("RENAME", "Enter name", initial: "alpha beta", action: "save", noun: "name")
    full = Layout.compute(80, 24).body
    small = Layout.compute(80, 7).body
    ov.render(Screen.new(MemoryBackend.new(80, 24)), full)
    ov.overlay_box(small).should be_nil

    field = ov.text_fields.first
    # Stale geometry from the 80x24 render sits on the field; click at its old coords after resize.
    gx = field.@last_x + 1
    gy = field.@last_y
    ov.handle_double_click(small, gx, gy).should eq(:pass)
    field.selection?.should be_false
    ov.handle_drag(small, gx + 4, gy)
    field.selection?.should be_false

    # Visible geometry still selects normally.
    ov.handle_double_click(full, gx, gy).should eq(:stay)
    field.selection?.should be_true
  end
end

private class ScrollRunner < PairRunner
  getter first = 0

  def draw_track : Nil
    @active_tab = :history
    screen = Screen.new(@backend)
    screen.scrollbars = @scrollbars = Scrollbars.new
    @scroll_layer = scroll_layer
    Frame.scroll_gauge(screen, Rect.new(1, 5, 20, 10), 100, @first, true) { |pos| @first = pos.top }
  end

  def motion(x : Int32, y : Int32) : Nil
    dispatch_drag(Layout.compute(80, 24), x, y)
  end

  def release : Nil
    finish_drag
  end
end

describe "Runner scrollbar capture" do
  it "follows the original track outside its columns until release" do
    runner = ScrollRunner.allocate
    runner.prepare
    runner.draw_track
    runner.press(20, 6)
    runner.motion(65, 17)
    runner.first.should eq(90)
    runner.release
    runner.motion(21, 5)
    runner.first.should eq(90)
    runner.clicks.should eq(0)
  end

  it "cancels a drag when a menu opens before redraw" do
    runner = ScrollRunner.allocate
    runner.prepare
    runner.draw_track
    runner.press(21, 5)
    runner.menu_open = true
    runner.motion(21, 15)
    runner.first.should eq(0)
  end
end
