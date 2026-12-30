require "../support/tui_probes"
require "../spec_helper"
require "../support/memory_backend"
require "../support/overlay_harness"

include Gori::Tui

# PickerOverlay / FilterPickerOverlay are the base the seven C4 selection-list modals
# share (issue #355). Each of them used to repeat the same dispatch by hand in runner.cr;
# unifying seven copies is exactly where a "harmless" tidy silently changes behaviour, so
# what is pinned here is the base's own contract, once, for every subclass at the same
# time. The per-modal files own the behaviour that actually differs.

# What the shell really hands an overlay on an 80x24 terminal: layout.body, which is
# 6 rows shorter and offset from OverlayHarness::DEFAULT_AREA (the whole screen).
private PROD_BODY = Gori::Tui::Rect.new(2, 4, 76, 18)

# Too short for a filter row, a result row and their frame, and too narrow for the plain pickers.
private NO_ROOM = Gori::Tui::Rect.new(0, 0, 20, 4)

private def flow_rows : Array(Gori::Store::FlowRow)
  (1..3).map do |i|
    Gori::Store::FlowRow.new(i.to_i64, 1_i64, "https", "GET", "h#{i}.test", 443, "/p#{i}",
      200, 100_i64, Gori::Store::FlowState::Complete, 50_i64, 1_i64, "text/plain")
  end
end

private def every_picker : Array(PickerOverlay)
  [
    FlowPicker.new(flow_rows, :a),
    SubtabPicker.new("FIND SUB-TAB", [
      SubtabPicker::Row.new(0, "first", "a"),
      SubtabPicker::Row.new(1, "second", "b"),
    ]),
    TabGotoPicker.new([
      TabGotoPicker::Row.new(:project, "Project", 1),
      TabGotoPicker::Row.new(:history, "History", 2),
    ]),
    LibraryPicker.new("SAVED", [
      LibraryPicker::Row.new(0, "first", "a"),
      LibraryPicker::Row.new(1, "second", "b"),
    ], "chain"),
    LinkPicker.new([LinkPicker::Row.new(Gori::Store::LinkOwnerKind::Issue, 1_i64,
      "#1 [high] t", "t", "h.test · open")]),
    LinksOverlay.new(Gori::Store::LinkOwnerKind::Issue, 1_i64),
    CopyPicker.new("COPY AS", [CopyMenu::Option.new("URL", 'u', "https://a.test/")]),
    SendPicker.new("Send selection to", "abc", SendMenu.destinations),
  ] of PickerOverlay
end

describe Gori::Tui::PickerOverlay do
  it "clamps the cursor at both ends for every picker" do
    every_picker.each do |ov|
      ov.move(-99)
      ov.selected.should eq(0), "#{ov.class} underflowed"
      ov.move(99)
      ov.selected.should eq({ov.entry_count - 1, 0}.max), "#{ov.class} overflowed"
    end
  end

  it "leaves the cursor alone on an empty list rather than going negative" do
    # entry_count 0 has no valid index; the pre-migration guards were `return if empty?`.
    [FlowPicker.new([] of Gori::Store::FlowRow, :a),
     SubtabPicker.new("FIND SUB-TAB", [] of SubtabPicker::Row),
     LinksOverlay.new(Gori::Store::LinkOwnerKind::Issue, 1_i64),
     CopyPicker.new("COPY AS", [] of CopyMenu::Option),
     SendPicker.new("Send selection to", "x", [] of SendMenu::Destination)].each do |ov|
      ov.entry_count.should eq(0), "#{ov.class} is not actually empty"
      ov.move(1)
      ov.selected.should eq(0)
      ov.set_selected(5)
      ov.selected.should eq(0)
    end
  end

  it "the wheel scrolls the list — the base routes handle_wheel to move" do
    ov = FlowPicker.new(flow_rows, :a)
    OverlayHarness.new(ov).wheel(2)
    ov.selected.should eq(2)
  end

  it "still centres a card in layout.body, not just in the harness's full screen" do
    # DEFAULT_AREA is the whole 80x24 screen; production gives 76x18 at (2,4). A card that
    # only fits in the former would be a nil box — an unclickable modal — in the real app.
    every_picker.each do |ov|
      box = ov.overlay_box(PROD_BODY)
      box.should_not be_nil, "#{ov.class} has no box at the production body size"
      b = box.not_nil!
      PROD_BODY.contains?(b.x, b.y).should be_true, "#{ov.class} starts outside the body"
      (b.right <= PROD_BODY.right).should be_true, "#{ov.class} overflows the body width"
      (b.bottom <= PROD_BODY.bottom).should be_true, "#{ov.class} overflows the body height"
    end
  end

  it "turns EVERY click into a dismiss once the terminal is too small to draw the card" do
    # Every pre-migration handler opened with `box.nil? || dismiss_zone? → close`. The base
    # has to keep that: with no card on screen there is nothing to hit, and swallowing the
    # click would strand the user in an invisible modal.
    every_picker.each do |ov|
      ov.overlay_box(NO_ROOM).should be_nil, "#{ov.class} still claims a box at 20x4"
      ov.handle_click(NO_ROOM, 5, 3).should eq(:cancel), "#{ov.class} swallowed a click with no card"
    end
  end
  it "answers a click on an EMPTY picker instead of raising out of the event loop" do
    # CopyPicker/SendPicker size their card from the widest row, via a max_of that throws
    # on an empty list — and the base calls overlay_box on EVERY click. Both open-sites
    # refuse to open an empty picker today, so this is unreachable; it is guarded because
    # the base now makes "a click outside dismisses" a promise for all seven, and an
    # Enumerable::EmptyError out of handle_click would take the event loop with it.
    area = Gori::Tui::Rect.new(0, 0, 80, 24)
    [CopyPicker.new("COPY AS", [] of CopyMenu::Option),
     SendPicker.new("Send selection to", "x", [] of SendMenu::Destination)].each do |ov|
      ov.overlay_box(area).should be_nil, "#{ov.class} sized a card from zero rows"
      ov.handle_click(area, 5, 5).should eq(:cancel)
    end

    # The filter pickers keep a fixed-size card, so an empty one still has a box: a click
    # inside is swallowed, a click outside dismisses. Neither may raise.
    [FlowPicker.new([] of Gori::Store::FlowRow, :a),
     SubtabPicker.new("FIND SUB-TAB", [] of SubtabPicker::Row)].each do |ov|
      box = ov.overlay_box(area).not_nil!
      ov.handle_click(area, box.x + 3, box.y + 4).should eq(:stay)
      ov.handle_click(area, 0, 0).should eq(:cancel)
    end
  end
end

private def provider_rows(n : Int32) : Array(OastProviderPicker::Row)
  (0...n).map do |i|
    OastProviderPicker::Row.new("k#{i}", "prov-#{i}", "interactsh", "srv#{i}.test", "project", false)
  end
end

private def session_rows(n : Int32) : Array(OastSessionPicker::Row)
  (0...n).map do |i|
    OastSessionPicker::Row.new(i.to_i64 + 1, "prov-#{i}", "abc#{i}.test", Time.utc, i, false)
  end
end

private def copy_options(n : Int32) : Array(CopyMenu::Option)
  (0...n).map { |i| CopyMenu::Option.new("label #{i}", 'a' + i, "x") }
end

# The four plain pickers, each with `n` rows.
private def plain_pickers(n : Int32) : Array(PlainPickerOverlay)
  dests = (0...n).map { |i| SendMenu::Destination.new("dest #{i}", 'a' + i, :decoder, "hint") }
  [
    OastProviderPicker.new(provider_rows(n), "GET PAYLOAD FROM"),
    OastSessionPicker.new(session_rows(n)),
    CopyPicker.new("COPY AS", copy_options(n)),
    SendPicker.new("Send selection to", "abc", dests),
  ] of PlainPickerOverlay
end

describe Gori::Tui::PlainPickerOverlay do
  it "draws no card for an empty list, so every click dismisses instead of raising" do
    # card_w is a max_of over the rows; the shell's empty guard is what keeps a click from
    # throwing Enumerable::EmptyError out of the event loop, for all four at once.
    area = Gori::Tui::Rect.new(0, 0, 80, 24)
    plain_pickers(0).each do |ov|
      ov.empty?.should be_true
      ov.overlay_box(area).should be_nil, "#{ov.class} sized a card from zero rows"
      ov.handle_click(area, 40, 12).should eq(:cancel)
    end
  end

  it "paints the selection bar on the selected row only" do
    area = Gori::Tui::Rect.new(0, 0, 80, 24)
    plain_pickers(3).each do |ov|
      ov.move(1)
      mb = MemoryBackend.new(80, 24)
      ov.render(Screen.new(mb), area)
      box = ov.overlay_box(area).not_nil!
      (0...3).each do |i|
        ry = box.y + 1 + i
        active = i == 1
        mb.grid[ry][box.x + 1].should eq(active ? '▎' : ' '), "#{ov.class} row #{i} bar"
        mb.bg_at(box.right - 2, ry).should eq(active ? Theme.accent_bg : Theme.panel), "#{ov.class} row #{i} bg"
      end
    end
  end

  it "picks only rows that were drawn on a height-clamped card" do
    # 25 rows in 12 lines: the card clamps to 10, so 8 rows show. The bottom border sits
    # where a ninth row would be and must not resolve to it.
    area = Gori::Tui::Rect.new(0, 0, 80, 12)
    plain_pickers(25).each do |ov|
      box = ov.overlay_box(area).not_nil!
      box.h.should eq(10)
      ov.render(Screen.new(MemoryBackend.new(80, 12)), area)
      ov.handle_click(area, box.x + 3, box.bottom - 1).should eq(:stay), "#{ov.class} picked off the border"
      ov.handle_click(area, box.x + 3, box.y + 8).should eq(:commit)
      ov.selected.should eq(7)
    end
  end

  it "keeps the OAST cards' wider floor as a hook, not the shell's" do
    # 30 columns leave a 26-cell card: wide enough for copy-as / send-to (floor 18), below
    # the OAST pickers' floor of 30.
    area = Gori::Tui::Rect.new(0, 0, 30, 12)
    plain_pickers(3).each do |ov|
      oast = ov.is_a?(OastProviderPicker) || ov.is_a?(OastSessionPicker)
      ov.overlay_box(area).nil?.should eq(oast), "#{ov.class} floor"
    end
  end
end

describe Gori::Tui::FilterPickerOverlay do
  it "draws and activates the scrolled result in an 80×12 terminal with a statusline" do
    area = Layout.compute(80, 12, statusline: true).body
    enter = Termisu::Event::Key.new(Termisu::Input::Key::Enter)
    every_picker.select(FilterPickerOverlay).each do |ov|
      ov.set_selected(0)
      ov.move(1)
      backend = MemoryBackend.new(80, 12)
      ov.render(Screen.new(backend), area)

      box = ov.overlay_box(area)
      box.should_not be_nil, "#{ov.class} should fit in the five-row body"
      box = box.not_nil!
      box.h.should eq(area.h)
      y = box.y + FilterPickerOverlay::LIST_OFFSET
      backend.grid[y][box.x + 1].should eq('▎'), "#{ov.class} should draw the selection"
      Runner.overlay_commit_visible?(ov, enter, area).should be_true
      ov.row_at(box, box.x + 3, y).should eq(1)
      ov.handle_click(area, box.x + 3, box.bottom - 1).should eq(:stay)
      ov.handle_click(area, box.x + 3, y).should eq(:commit)
      ov.selected.should eq(1)
    end
  end

  it "rejects Enter when the body is too short for any result row" do
    area = Layout.compute(80, 11, statusline: true).body
    enter = Termisu::Event::Key.new(Termisu::Input::Key::Enter)
    every_picker.select(FilterPickerOverlay).each do |ov|
      ov.overlay_box(area).should be_nil
      Runner.overlay_commit_visible?(ov, enter, area).should be_false
    end
  end

  it "reports :stay for a filter keystroke and :commit/:cancel only for ↵/esc" do
    # The raw vocabulary, not the harness's collapsed :open/:closed — a filter key that
    # leaked :commit would apply the modal on every character typed.
    ov = FlowPicker.new(flow_rows, :a)
    ov.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerA, char: 'h')).should eq(:stay)
    ov.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Down)).should eq(:stay)
    ov.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Backspace)).should eq(:stay)
    ov.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Enter)).should eq(:commit)
    ov.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Escape)).should eq(:cancel)
  end

  it "keeps a filter with no selectable rows open so the query can be corrected" do
    every_picker.select(FilterPickerOverlay).reject(LinkPicker).each do |picker|
      harness = OverlayHarness.new(picker)
      harness.type("zzzz")
      picker.entry_count.should eq(0), "#{picker.class} unexpectedly matched the query"
      harness.press(Termisu::Input::Key::Enter).should eq(:open)
      harness.commits.should eq(0)
      picker.query.should eq("zzzz")

      4.times { harness.press(Termisu::Input::Key::Backspace) }
      harness.press(Termisu::Input::Key::Enter).should eq(:closed)
      harness.commits.should eq(1)
    end
  end

  it "leaves the keys to the status row instead of repeating them in the card" do
    # The empty filter bar used to print the picker's whole `hint`, which the shell draws in
    # the status row for the open modal: one sentence, twice on one screen.
    filter_pickers = every_picker.select(FilterPickerOverlay)
    filter_pickers.size.should be >= 3
    filter_pickers.each do |ov|
      ov.footer_text.should contain("↑↓:Select"), "#{ov.class} no longer names its keys in the status row"
      h = OverlayHarness.new(ov)
      h.rendered?("↑/↓ select").should be_false, "#{ov.class} draws its key hint inside the card"
      h.rendered?("filter › ").should be_true, "#{ov.class} has no typed-bar prompt"
    end
  end

  it "drops control characters from the filter instead of typing them in" do
    # handle_key's `else` arm forwards whatever ev.char it is given, so the control guard
    # has to live in query_char — otherwise a stray tab or escape byte lands in the query
    # and silently filters every row away with no visible cause.
    ov = FlowPicker.new(flow_rows, :a)
    ov.query_char('\t')
    ov.query_char('\e')
    ov.entry_count.should eq(3)
    OverlayHarness.new(ov).rendered?("filter › h").should be_false # the query is still empty

    ov.query_char('h') # ...but a printable one does go in
    OverlayHarness.new(ov).rendered?("filter › h").should be_true
  end

  it "does not type a Ctrl chord's letter into the filter query" do
    # ^P over an open filter picker: Event::Key#char falls back to key.to_char, so the
    # event carries 'p' even though nothing printable was typed. query_char's own
    # `return if ch.control?` cannot see it — the char is the plain letter, not the C0 byte.
    ov = FlowPicker.new(flow_rows, :a)
    ov.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerP,
      Termisu::Input::Modifier::Ctrl)).should eq(:stay)
    OverlayHarness.new(ov).rendered?("filter › p").should be_false
  end

  it "does not type a Ctrl chord's letter under the CSI-u / Kitty parse either" do
    # There @char is attached explicitly, so the fallback is not what delivers the letter.
    kitty = FlowPicker.new(flow_rows, :a)
    kitty.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerP,
      Termisu::Input::Modifier::Ctrl, 'p')).should eq(:stay)
    OverlayHarness.new(kitty).rendered?("filter › p").should be_false
  end

  it "does not filter the list away when the operator presses the quit chord" do
    # quit_chord_claimed?(modal: true) is false, so ^C/^D reach the modal. 'c' appears in
    # no haystack ("get hN.test/pN 200"), so typing it empties the list under the operator.
    ov = FlowPicker.new(flow_rows, :a)
    ov.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerC,
      Termisu::Input::Modifier::Ctrl))
    ov.entry_count.should eq(3)
  end

  it "still types a plain printable, and an Alt chord's letter is inert too" do
    ov = FlowPicker.new(flow_rows, :a)
    ov.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerC, char: 'c'))
    ov.entry_count.should eq(0) # a real keystroke still filters
    OverlayHarness.new(ov).rendered?("filter › c").should be_true

    alt = FlowPicker.new(flow_rows, :a)
    alt.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerC,
      Termisu::Input::Modifier::Alt))
    alt.entry_count.should eq(3)
  end

  it "keeps LibraryPicker's own ^X delete working" do
    # LibraryPicker claims ^X before calling super, so the base's guard must not shadow it —
    # the subclass half of this base's contract, the way every_picker is the geometry half.
    deleted = [] of Int32
    ov = LibraryPicker.new("SAVED", [LibraryPicker::Row.new(0, "alpha", "spec")], "chain")
    ov.on_delete = ->(i : Int32) { deleted << i; nil }
    ov.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerX,
      Termisu::Input::Modifier::Ctrl)).should eq(:stay)
    deleted.should eq([0])
  end

  it "a committed character ends an in-progress IME composition" do
    # Otherwise the preedit underline lingers next to text that already committed.
    h = OverlayHarness.new(FlowPicker.new(flow_rows, :a))
    h.preedit("preedithere")
    h.rendered?("preedithere").should be_true
    h.type("h")
    h.rendered?("preedithere").should be_false
  end
end

describe Gori::Tui::PickerOverlay do
  it "clears picker selection bands when moving between rows" do
    every_picker.each do |picker|
      next if picker.entry_count < 2
      a, b = MemoryBackend.new(80, 24), MemoryBackend.new(80, 24)
      screen = Screen.new(a)
      picker.render(screen, PROD_BODY)
      picker.move(1)
      picker.render(screen, PROD_BODY)
      picker.render(Screen.new(b), PROD_BODY)
      a.cluster_grid.should eq(b.cluster_grid)
      a.bg_grid.should eq(b.bg_grid)
      a.fg_grid.should eq(b.fg_grid)
    end
  end
end
