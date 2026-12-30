require "../support/tui_probes"
require "../spec_helper"
require "../support/memory_backend"
require "../support/overlay_harness"

include Gori::Tui

private def fresh_overlay : HotkeysOverlay
  Gori::Settings.keymap_os = "auto"
  Gori::Settings.keymap_overrides = {} of String => Array(String)
  HotkeysOverlay.new(Gori::Verbs.registry)
end

private def start_hotkey_search(h : OverlayHarness) : Nil
  h.press(Termisu::Input::Key::Slash, '/')
end

# The settings:hotkeys overlay edits a working copy; its windowed draw + click hit-test
# stay in sync and the browse/capture state machine validates rebinds inline.
describe HotkeysOverlay do
  it "shows the controls that own the next key in browse, search and capture" do
    overlay = fresh_overlay
    keys = OverlayHarness.new(overlay)
    footer = -> {
      backend = MemoryBackend.new(140, 1)
      Overlay.footer(overlay).as(HintRow).draw(Screen.new(backend), 0, 0, 140)
      backend.row(0)
    }
    footer.call.should contain("Enter:Save")
    start_hotkey_search(keys)
    footer.call.should contain("Enter:Jump")
    footer.call.should_not contain(":Rebind")
    keys.press(Termisu::Input::Key::Escape)
    keys.press(Termisu::Input::Key::LowerE, 'e')
    footer.call.should contain("Press a key to bind")
    footer.call.should_not contain("Enter:Save")
    backend = MemoryBackend.new(40, 1)
    Chrome.render_status(Screen.new(backend), Rect.new(0, 0, 40, 1),
      focus: overlay.title, hints: Overlay.footer(overlay), companion: Mascot::Frame.new,
      activity: {"‖ Background job", Theme.muted})
    backend.row(0).should contain("Press a key")
    backend.row(0).should contain("Esc:Cancel")
    backend.row(0).should contain("‖")
  ensure
    reset_settings
  end

  it "returns a box on a normal area and nil only when genuinely too small" do
    o = fresh_overlay
    o.overlay_box(Rect.new(0, 0, 80, 30)).should_not be_nil
    o.overlay_box(Rect.new(0, 0, 80, 6)).should be_nil  # area.h-2 = 4 < 7
    o.overlay_box(Rect.new(0, 0, 30, 30)).should be_nil # area.w-4 = 26 < 32
  ensure
    reset_settings
  end

  # `reset_all` is what ⇧R runs, and its footer promises the BINDINGS — an operator who pinned
  # an OS profile did so on purpose, so it leaves the pin. The Preferences modal's ^R promises
  # both ("drop every rebinding and the OS profile pin"), which is why `reset_profile` exists
  # separately for that arm to call; folding it into reset_all would make ⇧R lie instead.
  it "keeps the OS profile pin on reset_all, and drops it only on reset_profile" do
    Gori::Settings.keymap_os = "linux"
    o = HotkeysOverlay.new(Gori::Verbs.registry)
    o.reset_all
    o.to_working[1].should eq("linux")

    o.reset_profile
    o.to_working[1].should eq(Gori::Settings::DEFAULT_KEYMAP_OS)
  ensure
    reset_settings
  end

  it "selects only binding rows (headers are skipped) and row_at ignores headers" do
    o = fresh_overlay
    box = o.overlay_box(Rect.new(0, 0, 80, 50)).not_nil!
    # The search row + divider precede the list; its first row is the first scope HEADER.
    o.row_at(box, box.x + 5, box.y + 3).should be_nil
    # a row further down lands on a binding (non-nil index)
    o.row_at(box, box.x + 5, box.y + 4).should_not be_nil
  ensure
    reset_settings
  end

  describe "explicit / search" do
    after_each do
      reset_settings
    end

    it "matches visible title and binding text while retaining the scope header" do
      by_title = fresh_overlay
      ht = OverlayHarness.new(by_title)
      start_hotkey_search(ht)
      ht.type("toggle capture")
      by_title.searching?.should be_true
      ht.rendered?("GLOBAL").should be_true
      ht.rendered?("Toggle capture").should be_true

      by_binding = fresh_overlay
      hb = OverlayHarness.new(by_binding)
      start_hotkey_search(hb)
      hb.type("shift-x")
      hb.rendered?("Clear history").should be_true
    end

    it "finds the same binding by compact, full and settings labels" do
      {"⇧B", "Shift+B", "shift-b", "^R", "Ctrl+R", "ctrl-r"}.each do |query|
        h = OverlayHarness.new(fresh_overlay)
        start_hotkey_search(h)
        h.type(query)
        h.rendered?(query.downcase.ends_with?("b") ? "Back to live" : "Send to Repeater").should be_true, query
      end
    end

    it "restores the match after erasing one composed glyph" do
      h = OverlayHarness.new(fresh_overlay)
      start_hotkey_search(h)
      h.type("toggle capture👩‍💻")
      h.rendered?("Toggle capture").should be_false
      h.press(Termisu::Input::Key::Backspace)
      h.rendered?("Toggle capture").should be_true
    end

    it "shows IME preedit only after / activates search" do
      o = fresh_overlay
      h = OverlayHarness.new(o)
      h.preedit("한")
      h.rendered?("한").should be_false
      start_hotkey_search(h)
      h.preedit("한")
      h.rendered?("한").should be_true
      o.footer_text.should contain("Type to search")
    end

    it "accepts a match with enter and returns to the full editor at that binding" do
      o = fresh_overlay
      h = OverlayHarness.new(o)
      start_hotkey_search(h)
      h.type("toggle capture")
      h.press(Termisu::Input::Key::Enter).should eq(:open)
      o.searching?.should be_false

      h.press(Termisu::Input::Key::LowerE, 'e')
      o.capturing?.should be_true
      h.press(Termisu::Input::Key::LowerY, 'y', alt: true)
      o.to_working[0]["capture.toggle"].should eq(Gori::Verb::Chord.new("y", alt: true))
    end

    it "cancels to the row focused before search, then a second esc closes" do
      control = fresh_overlay
      control.move(1)
      control.unbind_selected
      expected = control.to_working[0].keys.first

      o = fresh_overlay
      o.move(1)
      h = OverlayHarness.new(o)
      start_hotkey_search(h)
      h.type("toggle capture")
      # The hint has to name THIS esc, not the browse-mode one: here it clears the query and
      # the card stays up, where in browse mode esc discards the working copy and closes.
      # The popup card next door already words the two apart, and a hint that says "cancel"
      # over a key that does not cancel is the drift the sibling specs exist to catch.
      o.footer_text.should contain("Esc:Clear")
      o.footer_text.should_not contain("Esc:Cancel")
      h.press(Termisu::Input::Key::Escape).should eq(:open)
      o.searching?.should be_false
      o.footer_text.should contain("Esc:Cancel")
      o.unbind_selected
      o.to_working[0].keys.first.should eq(expected)
      # Unsaved now, so esc asks once before it discards (a rebind's "✓ bound" read as saved).
      o.unsaved?.should be_true
      h.press(Termisu::Input::Key::Escape).should eq(:open)
      h.rendered?("esc again discards").should be_true
      h.press(Termisu::Input::Key::Escape).should eq(:closed)
    end

    it "drops the pane's caret when the terminal is too small to draw the card at all" do
      # The degraded line is the only thing on screen, but the pane underneath has already
      # drawn its own editor caret into this frame — and the shell hands the hardware cursor
      # to whatever `desired_cursor` last held. Without clearing it here the caret blinks
      # through the "larger window" message, at a column belonging to a hidden pane.
      screen = Screen.new(MemoryBackend.new(30, 6))
      screen.cursor(4, 2)
      fresh_overlay.render(screen, Rect.new(0, 0, 30, 6))
      screen.desired_cursor.should be_nil
    end

    it "keeps search open and safe when nothing matches" do
      o = fresh_overlay
      h = OverlayHarness.new(o)
      start_hotkey_search(h)
      h.type("zzzznotahotkey")
      h.rendered?("no key bindings match").should be_true
      h.press(Termisu::Input::Key::Enter).should eq(:open)
      o.searching?.should be_true
      o.to_working[0].should be_empty
    end

    it "treats browse mnemonics as query text and ignores modified chords" do
      o = fresh_overlay
      h = OverlayHarness.new(o)
      start_hotkey_search(h)
      h.type("exrRjk")
      h.press(Termisu::Input::Key::LowerX, 'x', ctrl: true)
      h.press(Termisu::Input::Key::LowerR, 'r', alt: true)
      o.searching?.should be_true
      o.capturing?.should be_false
      o.to_working[0].should be_empty
      o.to_working[1].should eq("auto")
    end

    it "keeps slash bindable while raw capture has precedence" do
      o = fresh_overlay
      o.begin_capture
      o.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Slash, char: '/')).should eq(:stay)
      o.searching?.should be_false
      o.capturing?.should be_false
      o.to_working[0].values.first.should eq(Gori::Verb::Chord.new("/"))
    end
  end

  it "captures a valid chord into the working copy and leaves capture mode" do
    o = fresh_overlay
    o.capturing?.should be_false
    o.begin_capture
    o.capturing?.should be_true
    o.apply_capture(Gori::Verb::Chord.new("y", alt: true)) # alt-y: not reserved, no Global conflict
    o.capturing?.should be_false
    working, _ = o.to_working
    working.size.should eq(1)
    working.values.first.should eq(Gori::Verb::Chord.new("y", alt: true))
  ensure
    reset_settings
  end

  it "stays in capture mode and records nothing on a reserved key" do
    o = fresh_overlay
    o.begin_capture
    o.apply_capture(Gori::Verb::Chord.new("c", ctrl: true)) # ^C: reserved (quit)
    o.capturing?.should be_true
    o.to_working[0].should be_empty
  ensure
    reset_settings
  end

  # `repeater.toggle-resp-hex` has no chord of its own: ^X reaches it through Toggle hex edit
  # (`chord_of:`, #1295). Its row said "(unbound)" while the menu and Help said ^X, and `x`
  # wrote an unbind that changed nothing the operator presses.
  it "shows a borrowed key as its owner's, and leaves it to the owner's row" do
    o = fresh_overlay
    h = OverlayHarness.new(o)
    start_hotkey_search(h)
    h.type("hex dump")
    h.press(Termisu::Input::Key::Enter).should eq(:open)
    h.rendered?("Ctrl+X (via Toggle hex edit)").should be_true

    h.press(Termisu::Input::Key::LowerX, 'x')
    h.press(Termisu::Input::Key::LowerR, 'r')
    h.press(Termisu::Input::Key::LowerE, 'e')
    o.capturing?.should be_false
    o.to_working[0].should be_empty
    h.rendered?("this key follows Toggle hex edit").should be_true
  ensure
    reset_settings
  end

  it "reflects a displaced default and its restoration in the unsaved preview" do
    Gori::Settings.keymap_overrides = {"intercept.direction" => ["/"]}
    overlay = HotkeysOverlay.new(Gori::Verbs.registry)
    h = OverlayHarness.new(overlay)
    start_hotkey_search(h)
    h.type("catch condition")
    h.rendered?("(unbound)").should be_true
    h.press(Termisu::Input::Key::Enter)
    overlay.reset_all
    frame = h.render
    row = (0...24).map { |i| frame.row(i) }.find!(&.includes?("Catch condition"))
    row.should contain("/")
    row.should_not contain("(unbound)")
  ensure
    reset_settings
  end

  it "unbinds (nil) and resets (removes) the selected binding in the working copy" do
    o = fresh_overlay
    o.unbind_selected
    working, _ = o.to_working
    working.size.should eq(1)
    working.values.first.should be_nil # explicit unbind
    o.reset_selected
    o.to_working[0].should be_empty # back to default
  ensure
    reset_settings
  end

  it "does not read a Ctrl chord as the bare letter in browse mode" do
    # `elsif c = ev.char` had no modifier guard, and Event::Key#char falls back to
    # `key.to_char` — so every Ctrl+letter arrived here as the bare letter. ^X (stop/hex in
    # six scopes, high-traffic muscle memory) ran unbind_selected, setting the highlighted
    # verb to an explicit unbind that ↵ then persisted. ^R reset it, ^E armed capture, ^J/^K
    # moved. Every sibling dispatcher already guards this (Runner#handle_palette_key,
    # #handle_space_menu_key, TabController#handle_subtab_filter_key).
    o = fresh_overlay
    h = OverlayHarness.new(o)

    # char nil → the key.to_char fallback, which is the shape the Ctrl+letter parser emits.
    h.press(Termisu::Input::Key::LowerX, ctrl: true).should eq(:open)
    o.to_working[0].should be_empty
    # …and the Kitty shape, which attaches the char explicitly.
    h.press(Termisu::Input::Key::LowerX, 'x', ctrl: true).should eq(:open)
    o.to_working[0].should be_empty

    h.press(Termisu::Input::Key::LowerR, ctrl: true).should eq(:open)
    o.to_working[0].should be_empty # ^R is not reset_selected
    h.press(Termisu::Input::Key::UpperR, 'R', ctrl: true).should eq(:open)
    o.to_working[0].should be_empty
    h.press(Termisu::Input::Key::LowerE, ctrl: true).should eq(:open)
    o.capturing?.should be_false # ^E does not arm capture

    # Positive control: the bare letters still do their job, so the guard cannot pass by
    # breaking the feature it protects.
    h.press(Termisu::Input::Key::LowerX, 'x').should eq(:open)
    working, _ = o.to_working
    working.size.should eq(1)
    working.values.first.should be_nil # explicit unbind
  ensure
    reset_settings
  end

  it "still records a modified chord in CAPTURE mode, where it is legitimate input" do
    # HotkeysOverlay is the one overlay whose raw_key_capture? is true, and only while
    # capturing — the browse-mode guard must not reach that path or the rebinder could no
    # longer bind any Ctrl/Alt chord at all.
    o = fresh_overlay
    o.begin_capture
    o.capturing?.should be_true
    o.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerY,
      Termisu::Input::Modifier::Alt, nil)).should eq(:stay)
    o.capturing?.should be_false
    o.to_working[0].values.first.should eq(Gori::Verb::Chord.new("y", alt: true))
  ensure
    reset_settings
  end

  it "treats ^X in capture as a binding attempt, never as the browse unbind" do
    o = fresh_overlay
    o.begin_capture
    o.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerX,
      Termisu::Input::Modifier::Ctrl, nil)).should eq(:stay)
    # Whether the validator accepts ^X or rejects it inline is its business; what must never
    # happen is the browse-mode unbind writing a nil into the working copy.
    o.to_working[0].each_value { |v| v.should_not be_nil }
  ensure
    reset_settings
  end

  it "cycles the OS profile through the known set" do
    o = fresh_overlay
    o.to_working[1].should eq("auto")
    o.cycle_profile(1)
    Gori::Hotkeys::PROFILES.should contain(o.to_working[1])
    o.to_working[1].should_not eq("auto")
  ensure
    reset_settings
  end
end

private def reset_settings
  Gori::Settings.keymap_os = "auto"
  Gori::Settings.keymap_overrides = {} of String => Array(String)
end

describe "HotkeysOverlay — leaving with unsaved rebinds" do
  it "asks once on a click outside the card, as it does on esc" do
    o = fresh_overlay
    o.move(1)
    o.unbind_selected
    o.unsaved?.should be_true
    area = Rect.new(0, 0, 120, 40)
    o.handle_click(area, 0, 0).should eq(:stay)   # outside: warns instead of discarding
    o.handle_click(area, 0, 0).should eq(:cancel) # again: discards
  end

  # A double-click outside is two presses at the shell: the second reaches
  # `handle_double_click` first, and a `:pass` there becomes a click that discards unseen.
  it "keeps a double-click outside from answering the question its first press asked" do
    o = fresh_overlay
    o.move(1)
    o.unbind_selected
    area = Rect.new(0, 0, 120, 40)
    o.handle_click(area, 0, 0).should eq(:stay)
    o.handle_double_click(area, 0, 0).should eq(:stay)
  end

  it "asks on ^P too, and goes on the second" do
    o = fresh_overlay
    o.move(1)
    o.unbind_selected
    jumped = 0
    o.on_palette = -> { jumped += 1; nil }
    ctrl_p = Termisu::Event::Key.new(Termisu::Input::Key::LowerP, Termisu::Input::Modifier::Ctrl)
    o.handle_key(ctrl_p)
    jumped.should eq(0)
    o.handle_key(ctrl_p)
    jumped.should eq(1)
  end
end

describe "Key binding navigation and staged search" do
  after_each { reset_settings }

  it "moves by binding across headers and leaves incomplete page jumps in place" do
    o = fresh_overlay
    all = o.@rows.each_index.select { |i| o.@rows[i].kind == :binding }.to_a
    o.move(all.size - 1)
    o.@selected.should eq(all.last)
    o.move(-all.size)
    o.@selected.should eq(all.last)
    o.move(1 - all.size)
    o.@selected.should eq(all.first)
    harness = OverlayHarness.new(o)
    start_hotkey_search(harness)
    harness.type("copy")
    visible = o.@visible.select { |i| o.@rows[i].kind == :binding }
    visible.size.should be > 1
    o.set_selected(visible.first)
    o.move(visible.size - 1)
    o.@selected.should eq(visible.last)
    harness.press(Termisu::Input::Key::Escape)
    o.@selected.should eq(all.first)
    o.entry_count.should eq(o.@rows.size)
  end

  it "rebuilds the search spelling after a staged rebind, unbind and reset" do
    o = fresh_overlay
    h = OverlayHarness.new(o)
    start_hotkey_search(h)
    h.type("toggle capture")
    h.press(Termisu::Input::Key::Enter)
    o.begin_capture
    o.apply_capture(Gori::Verb::Chord.new("y", alt: true))
    o.capturing?.should be_false
    start_hotkey_search(h)
    h.type("alt-y")
    matches = -> { o.@visible.any? { |i| o.@rows[i].verb_id == "capture.toggle" } }
    matches.call.should be_true
    h.press(Termisu::Input::Key::Escape)
    o.unbind_selected
    start_hotkey_search(h)
    h.type("alt-y")
    matches.call.should be_false
    h.press(Termisu::Input::Key::Escape)
    o.reset_selected
    o.unsaved?.should be_false
    start_hotkey_search(h)
    h.type("toggle capture")
    matches.call.should be_true
  end

  it "distinguishes two explicit unbinds of different actions at equal map sizes" do
    Gori::Settings.keymap_overrides = {"capture.toggle" => [] of String}
    o = HotkeysOverlay.new(Gori::Verbs.registry)
    o.unsaved?.should be_false
    Gori::Settings.keymap_overrides = {"intercept.direction" => [] of String}
    o.unsaved?.should be_true
    o.reset
    o.unsaved?.should be_false
  end

  it "updates an existing search after changing the preview platform" do
    o = fresh_overlay
    h = OverlayHarness.new(o)
    find_option = -> {
      start_hotkey_search(h)
      h.type("option+y")
      result = o.@visible.any? { |i| o.@rows[i].verb_id == "capture.toggle" }
      h.press(Termisu::Input::Key::Escape)
      result
    }
    Gori::Settings.keymap_overrides = {"capture.toggle" => ["alt-y"]}
    o.reset
    o.cycle_profile(1)
    find_option.call.should be_true
    o.cycle_profile(1)
    # The complete spelling still matches by chord, even on Linux.
    find_option.call.should be_true
    start_hotkey_search(h)
    h.type("option+")
    o.@visible.any? { |i| o.@rows[i].verb_id == "capture.toggle" }.should be_false
  end
end

describe HotkeysOverlay do
  it "repaints the old selection and finds a scope by its rendered heading" do
    overlay = fresh_overlay
    a, b = MemoryBackend.new(80, 24), MemoryBackend.new(80, 24)
    area = Rect.new(0, 0, 80, 24)
    screen = Screen.new(a)
    overlay.render(screen, area)
    overlay.move(1)
    overlay.render(screen, area)
    overlay.render(Screen.new(b), area)
    a.cluster_grid.should eq(b.cluster_grid)
    a.fg_grid.should eq(b.fg_grid)
    a.bg_grid.should eq(b.bg_grid)

    keys = OverlayHarness.new(overlay)
    start_hotkey_search(keys)
    keys.type("global")
    overlay.render(screen, area)
    a.contains?("GLOBAL").should be_true
  end
end
