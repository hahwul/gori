require "../support/tui_contract"
require "../support/tui_probes"
require "../support/fake_context"

include Gori::Tui

private class MonoHintsBackend < MemoryBackend
  getter bold = Set(Int32).new

  def put(x : Int32, y : Int32, grapheme : Char | String, fg : Color, bg : Color, attr : Attribute) : Nil
    attr == Attribute::Bold ? @bold.add(x) : @bold.delete(x)
    super(x, y, grapheme, Color.default, Color.default, attr)
  end
end

private def draw_hints(row : HintRow, width : Int32)
  backend = MemoryBackend.new(width + 1, 1)
  row.draw(Screen.new(backend), 0, 0, width)
  backend.row(0)[width].should eq(' ')
  backend
end

private def overlay_line(overlay : Overlay, width : Int32 = 120) : String
  draw_hints(Overlay.footer(overlay).as(HintRow), width).row(0).strip
end

describe "Dialog shortcuts" do
  it "reflects the next field, validation and save choices" do
    color = CustomColorOverlay.new
    overlay_line(color).should contain("Enter:Next")
    color.move(1)
    overlay_line(color).should contain("Enter:Fix")
    valid = CustomColorOverlay.new(name: "ocean", hex: "#336699")
    valid.move(1)
    overlay_line(valid).should contain("Enter:Save")
    form = ColumnOverlay.new
    overlay_line(form).should_not contain(":Options")
    form.move(1)
    overlay_line(form).should contain(":Options")
  end

  it "omits actions that require a selection" do
    columns = ColumnsOverlay.new([] of Gori::Store::DisplayColumn)
    overlay_line(columns).should eq("a:Add  Esc:Close")
    picker = SubtabPicker.new("Find", [SubtabPicker::Row.new(0, "Alpha", "")])
    overlay_line(picker).should contain("Enter:Jump")
    picker.query_char('x')
    overlay_line(picker).should_not contain(":Jump")
  end

  it "updates tab bar visibility and keeps both unsaved-edit choices together" do
    tabs = TabsOverlay.new
    overlay_line(tabs).should contain("Space:Hide")
    tabs.toggle_selected.should be_true
    overlay_line(tabs).should contain("Space:Show")
    tabs.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Escape))
    overlay_line(tabs).should eq("Not saved  Enter:Save  Esc:Discard")
    overlay_line(tabs, 18).should eq("↵:Save Esc:Discard")
  end

  it "switches from group navigation to the field and a pending discard" do
    prefs = PreferencesOverlay.new
    overlay_line(prefs).should contain("Enter:Fields")
    prefs.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Down))
    overlay_line(prefs).should contain("Enter:Save")
    prefs.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Right))
    prefs.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Escape))
    overlay_line(prefs).should contain("Esc:Discard")
  end
end

describe HintRow do
  it "trims the last optional pairs first and leaves explicit decisions and clicks intact" do
    row = HintRow.new
    row.add("a", "Keep", :secondary, click: :keep)
    row.add("b", "Omit", :extra)
    row.enter("Open")
    row.tab("Pane")
    row.add("c", "Copy", :secondary)
    row.add("d", "Later", :secondary)
    row.menu_exit("Tabs")
    row.navigation!
    row.plain.should eq("a:Keep  Enter:Open  Tab:Pane  c:Copy  Space:Menu  Esc:Tabs")
    fit = row.fit(row.width)
    fit.width.should eq(Screen.draw_width(row.plain))
    row.click_at(0, fit).should eq(:keep)
    row.click_at(6, fit).should be_nil
    draw_hints(HintRow.discard.navigation!, 18).row(0).strip.should eq("↵:Save Esc:Discard")
  end

  it "fits written keys and the mode in 40 columns using one of the two edit keys" do
    registry = Gori::Verbs.registry
    row = HintRow.new(registry, ascii: true)
    row.edit
    row.menu_exit("Strip")
    line = Chrome.status_row(row.navigation!, "REQUEST · READ", 40)
    line.strip.should eq("READ Enter:Edit Space:Menu Esc:Strip")
    row = NavigationHints.tabs(registry, more: false, ascii: true)
    Chrome.status_row(row, "TABS", 40).should contain("Enter:Open  Ctrl+P:Palette  ?:Help")
  end

  it "shows the main action before the companion and restores the click target on resize" do
    row = HintRow.new(ascii: false)
    row.enter("Edit")
    row.menu_exit("Strip")
    args = {focus: "REQUEST · READ", hints: row.navigation!, companion: Mascot::Frame.new}
    {40, 80, 40}.each do |width|
      rect = Layout.compute(width, 24).status
      backend = MemoryBackend.new(width, 24)
      Chrome.render_status(Screen.new(backend), rect, **args)
      line = backend.row(rect.y)
      line.should contain("READ")
      if width == 40
        line.should contain("↵:Edit Space:Menu Esc:Strip")
        line.should_not contain(Mascot::WALL_L)
        Chrome.status_bar_chip_at(rect, rect.right - 2, rect.y, **args).should be_nil
      else
        line.should contain("REQUEST · READ")
        x = line.rindex(Mascot::WALL_L).not_nil!
        Chrome.status_bar_chip_at(rect, x, rect.y, **args).should eq(:companion)
      end
    end
  end

  it "retains key emphasis in monochrome and leaves counts and prose plain" do
    row = HintRow.new
    row.enter("Open")
    row.note("Esc:Back  2/3")
    backend = MonoHintsBackend.new(40, 1)
    row.draw(Screen.new(backend), 0, 0, 40)
    backend.row(0).strip.should eq("Enter:Open  Esc:Back  2/3")
    backend.bold.should eq((0..4).to_set)
  end

  it "limits bare Vim motions to READ, retaining Find while typing" do
    old = Gori::Settings.editor_keyset
    begin
      Gori::Settings.editor_keyset = "vim"
      registry = Gori::Verbs.registry
      read = HintRow.new(registry)
      read.editor_navigation(false)
      draw_hints(read, 60).row(0).should contain("/:Find")
      insert = HintRow.new(registry)
      insert.editor_navigation(true)
      draw_hints(insert, 60).row(0).should contain("Ctrl+F:Find")
    ensure
      Gori::Settings.editor_keyset = old
    end
  end

  it "separates key, punctuation and action using the active theme" do
    row = HintRow.new(Gori::Verbs.registry)
    row.add("Enter", "Open")
    backend = draw_hints(row, 10)
    backend.row(0).strip.should eq("Enter:Open")
    backend.fg_at(4, 0).should eq(Theme.focus_gold)
    backend.fg_at(5, 0).should eq(Theme.muted)
    backend.fg_at(6, 0).should eq(Theme.text)
  end

  it "reserves whole pairs by priority, measuring the actual cell width" do
    row = HintRow.new(Gori::Verbs.registry, ascii: false)
    row.add("a", "A", :secondary)
    row.add("Enter", "열기", :primary, compact: "↵")
    row.add("Esc", "Back", :exit)
    row.width.should eq(25)
    draw_hints(row, 15).row(0).strip.should eq("Esc:Back")
    draw_hints(row, 16).row(0).should contain("↵:")
    draw_hints(row, 16).row(0).should_not contain("a:A")
    draw_hints(row, 21).row(0).should contain("a:A")
  end

  it "expands later labels in spare cells while keeping every higher-priority pair and click target" do
    row = HintRow.new(ascii: false)
    row.add("Shift+Tab", "Prev", :essential, compact: "⇧↹", click: :prev)
    row.add("Tab", "Next", compact: "↹", click: :next)
    row.add("Esc", "Back", :exit)
    row.add("?", "Help", :extra)
    line = "⇧↹:Prev  Tab:Next  Esc:Back"
    width = Screen.draw_width(line)
    draw_hints(row, width).row(0).strip.should eq(line)
    fitted = row.fit(width)
    fitted.width.should eq(width)
    row.click_at(6, fitted).should eq(:prev)
    row.click_at(7, fitted).should be_nil
    row.click_at(16, fitted).should eq(:next)
    row.click_at(17, fitted).should be_nil
    draw_hints(row, row.width).row(0).strip.should eq("Shift+Tab:Prev  Tab:Next  Esc:Back  ?:Help")
  end

  it "keeps long feedback plain beside the exit and restores its full text when space returns" do
    row = HintRow.new
    message = "copied ^P: 한글 문서 to clipboard"
    row.feedback(message)
    row.add("Esc", "Close", :exit)
    # Read each cluster once. A wide glyph's trailing cell has no text.
    visible = ->(backend : MemoryBackend) {
      String.build do |io|
        backend.cluster_grid[0].each_with_index do |cluster, x|
          io << cluster unless backend.cont_grid[0][x]
        end
      end.strip
    }
    small = draw_hints(row, row.required_width)
    visible.call(small).should eq("copied ^P: 한글… Esc:Close")
    small.fg_at(0, 0).should eq(Theme.muted)
    visible.call(draw_hints(row, row.width)).should eq("#{message}  Esc:Close")
  end

  it "uses the effective binding and never resurrects an unbound default" do
    previous = Gori::Settings.keymap_overrides
    old_os = Gori::Settings.keymap_os
    old_keyset = Gori::Settings.editor_keyset
    begin
      Gori::Settings.keymap_overrides = {"history.query" => ["g"]}
      row = HintRow.new(Gori::Verbs.registry)
      row.verb("history.query", "Filter")
      draw_hints(row, 40).row(0).strip.should eq("g:Filter")
      Gori::Settings.keymap_overrides = {"history.query" => [] of String}
      registry = Gori::Verbs.registry
      here = ActionContext.capture(registry, detail: false, focus: :body, scope: Gori::Verb::Scope::Body, pane_section: :common)
      path = Gori::Hotkeys.menu_path(registry, "history.query", steps: true).not_nil!
      %w[auto linux darwin windows].each do |os|
        Gori::Settings.keymap_os = os
        Gori::Verb::Keyset::NAMES.each do |keyset|
          Gori::Settings.editor_keyset = keyset
          row = HintRow.new(registry, menu: HintRow::Menu.new(here, FakeExecContext.new))
          row.verb("history.query", "Filter")
          draw_hints(row, 40).row(0).strip.should eq("#{path}:Filter")
        end
      end
    ensure
      Gori::Settings.keymap_overrides = previous
      Gori::Settings.keymap_os = old_os
      Gori::Settings.editor_keyset = old_keyset
    end
  end

  it "uses the Notes menu for the current focus only, and never where Space types" do
    registry = Gori::Verbs.registry
    ctx = FakeExecContext.new
    ctx.current_tab = :notes
    {:body, :subtabs}.each do |focus|
      here = ActionContext.capture(registry, detail: false, focus: focus,
        scope: Gori::Verb::Scope::Notes, pane_section: :common)
      row = HintRow.new(registry, ascii: false, menu: HintRow::Menu.new(here, ctx))
      row.menu_route("notes.new", "New")
      path = Gori::Hotkeys.menu_path(registry, "notes.new", steps: true, strip_focus: focus == :subtabs)
      draw_hints(row, 40).row(0).strip.should eq("#{path}:New")
      chip = Gori::Hotkeys.menu_chip(registry, "notes.new", strip_focus: focus == :subtabs)
      draw_hints(row, 8).row(0).strip.should eq("#{chip}:New")
    end
    row = HintRow.new(registry)
    row.menu_route("notes.new", "New")
    row.width.should eq(0)
    ctx.current_tab = :history
    here = ActionContext.capture(registry, detail: false, focus: :body,
      scope: Gori::Verb::Scope::Body, pane_section: :common)
    row = HintRow.new(registry, menu: HintRow::Menu.new(here, ctx))
    row.menu_route("notes.new", "New")
    row.width.should eq(0)
    row.verb("notes.new", "New")
    draw_hints(row, 40).row(0).strip.should eq("Ctrl+N:New")
  end

  it "keeps ASCII names on a narrow console" do
    row = HintRow.new(Gori::Verbs.registry, ascii: true)
    row.arrows("Move")
    row.add("Enter", "Open", compact: "↵")
    row.verb("history.clear", "Clear")
    draw_hints(row, 40).row(0).strip.should eq("Up/Down:Move  Enter:Open  Shift+X:Clear")
    draw_hints(row, 20).row(0).strip.should eq("Enter:Open")
  end

  it "trims feedback from the right even when the text resembles a menu shortcut" do
    {"^P palette", "space cmds"}.each do |tail|
      text = "saved · draft · #{tail}"
      Chrome.fit_hints(Chrome::Notice.new(text), 18).should eq("saved · draft …")
      Chrome.fit_hints(text, 18).should eq("saved · draft …")
    end
    Chrome.fit_hints(Chrome::Notice.new("저장 · 한글 · ^P palette"), 13).should eq("저장 · 한글 …")
    Chrome.fit_hints(Chrome::Notice.new("한글 문서"), 3).should eq("한…")
  end

  it "reclaims a readable notice prefix beside a long badge and keeps chip hit testing aligned" do
    args = {focus: "DOCUMENT EDITOR · READ", hints: Chrome::Notice.new("draft ^P: saved · yesterday"),
            time: "01:23 PM", resource: "CPU 1%", companion: Mascot::Frame.new}
    {40, 80, 120}.each do |width|
      rect = Rect.new(0, 0, width, 1)
      backend = MemoryBackend.new(width, 1)
      Chrome.render_status(Screen.new(backend), rect, **args)
      line = backend.row(0)
      line.should contain("READ")
      line.should contain("draft ^P: saved")
      line.should_not contain("DOCUMENT") if width == 40
      left = line.rindex(Mascot::WALL_L).not_nil!
      Chrome.status_bar_chip_at(rect, left, 0, **args).should eq(:companion)
    end
  end

  it "keeps the companion clickable as readouts yield" do
    row = HintRow.new(Gori::Verbs.registry)
    row.add("Enter", "Open", compact: "↵")
    row.add("Space", "Menu", :essential)
    row.add("Esc", "Tabs", :exit)
    args = {focus: "BODY", hints: row, resource: "CPU 1%", time: "01:23 PM", companion: Mascot::Frame.new}
    (40..120).each do |width|
      rect = Rect.new(0, 0, width, 1)
      backend = MemoryBackend.new(width, 1)
      Chrome.render_status(Screen.new(backend), rect, **args)
      line = backend.row(0)
      line.should contain("Esc:Tabs")
      right = line.rindex(Mascot::WALL_R).not_nil!
      left = line.rindex(Mascot::WALL_L, right).not_nil!
      Chrome.status_bar_chip_at(rect, left, 0, **args).should eq(:companion)
      Chrome.status_bar_chip_at(rect, left - 2, 0, **args).should be_nil
    end
  end

  it "keeps the mode, exit, LIVE and the companion on a 40-column editor" do
    row = HintRow.new(Gori::Verbs.registry)
    row.add("Space", "Menu", :essential)
    row.add("Esc", "Unmark", :exit)
    rect = Rect.new(0, 0, 40, 1)
    backend = MemoryBackend.new(40, 1)
    args = {focus: "REQUEST · READ", hints: row, live: true, companion: Mascot::Frame.new}
    Chrome.render_status(Screen.new(backend), rect, **args)
    line = backend.row(0)
    line.should contain("READ")
    line.should_not contain("REQUEST")
    line.should contain("Esc:Unmark")
    line.should contain("LIVE")
    left = line.rindex(Mascot::WALL_L).not_nil!
    Chrome.status_bar_chip_at(rect, left, 0, **args).should eq(:companion)
  end

  it "retains the exit and the chip target beside a wide title as activity changes" do
    (40..100).each do |width|
      rect = Layout.compute(width, 24).status
      backend = MemoryBackend.new(width, 24)
      screen = Screen.new(backend)
      args = {focus: "아주 긴 대화상자 제목과 설정", hints: HintRow.input("Save", "Cancel"), companion: Mascot::Frame.new}
      Chrome.render_status(screen, rect, **args)
      original = backend.row(rect.y)
      active = args.merge({activity: {"‖ Background job", Theme.muted}})
      Chrome.render_status(screen, rect, **active)
      line = backend.row(rect.y)
      line.should contain("Esc:Cancel")
      line.should contain("‖")
      line[rect.right..].strip.should be_empty
      left = line.rindex(Mascot::WALL_L).not_nil!
      Chrome.status_bar_chip_at(rect, left, rect.y, **active).should eq(:companion)
      Chrome.status_bar_chip_at(rect, left - 2, rect.y, **active).should be_nil
      Chrome.render_status(screen, rect, **args)
      backend.row(rect.y).should eq(original)
    end
  end

  it "reserves the first essential pair even on the tab bar without Esc" do
    rect = Layout.compute(40, 24).status
    backend = MemoryBackend.new(40, 24)
    row = NavigationHints.tabs(Gori::Verbs.registry, false)
    Chrome.render_status(Screen.new(backend), rect, focus: "TABS", hints: row,
      companion: Mascot::Frame.new, activity: {"‖ Background activity", Theme.muted})
    backend.row(rect.y).should contain(":Open")
  end

  it "fits both action lengths and maps clicks to the visible pair, even for a single letter" do
    {false, true}.each do |ascii|
      row = HintRow.new(ascii: ascii)
      row.add("z", "Back to live", compact_action: "Live", click: :live)
      row.add("Esc", "Tabs", :exit, click: :tabs)
      {16 => "z:Live  Esc:Tabs", 24 => "z:Back to live  Esc:Tabs"}.each do |width, expected|
        draw_hints(row, width).row(0).strip.should eq(expected)
        fitted = row.fit(width)
        start = expected.index!("Esc")
        row.click_at(start - 3, fitted).should eq(:live)
        row.click_at(start - 1, fitted).should be_nil
        row.click_at(start, fitted).should eq(:tabs)
        row.click_at(width, fitted).should be_nil
      end
    end
  end

  it "keeps typed sequences and click targets atomic for wide keys and ASCII" do
    row = HintRow.new(ascii: false)
    row.add("Enter", "열기", compact: "↵", click: :open)
    row.add("Esc", "Back", :exit)
    fitted = row.fit(16)
    fitted.width.should eq(16)
    (0..5).each { |x| row.click_at(x, fitted).should eq(:open) }
    row.click_at(6, fitted).should be_nil
    row.click_at(8, fitted).should be_nil
    row.click_at(0, row.fit(9)).should be_nil
    ascii = HintRow.new(ascii: true)
    ascii.chord(Gori::Verb::Chord.new("d"), "Delete line", repeat: true)
    draw_hints(ascii, 50).row(0).strip.should eq("d -> d:Delete line")
  end

  it "retains both modifiers when shortening a combined chord" do
    row = HintRow.new(ascii: false)
    row.chord(Gori::Verb::Chord.new("x", ctrl: true, alt: true), "Example")
    draw_hints(row, 11).row(0).strip.should eq("⌥^X:Example")
  end

  it "keeps drawing and click targets within the fitted cells through repeated resizes" do
    {false, true}.each do |ascii|
      row = HintRow.new(ascii: ascii)
      row.add("Enter", "열기", compact: "↵", click: :open)
      row.feedback("한글 e\u0301 👩‍💻 " * 5 + "done")
      row.add("Esc", "Back", :exit, click: :back)
      row.add("Shift+Tab", "Prev", :extra, compact: "⇧↹", click: :prev)
      backend = MemoryBackend.new(164, 1)
      screen = Screen.new(backend)
      (0..160).each do |i|
        room = i.even? ? i // 2 : 160 - i // 2
        fitted = row.fit(room)
        fitted.width.should be <= room
        screen.fill(Rect.new(0, 0, 164, 1), Theme.panel)
        row.draw(screen, 2, 0, fitted)
        line = backend.row(0)
        line[0, 2].should eq("  ")
        line[2 + fitted.width..].strip.should be_empty
        line.rstrip.size.should eq(fitted.width.zero? ? 0 : fitted.width + 2)
        row.click_at(-1, fitted).should be_nil
        row.click_at(fitted.width, fitted).should be_nil
        {":열기" => :open, ":Back" => :back, ":Prev" => :prev}.each do |suffix, target|
          next unless x = line.index(suffix[0, 2])
          row.click_at(x - 2, fitted).should eq(target)
          last = x - 2 + Screen.draw_width(suffix) - 1
          row.click_at(last, fitted).should eq(target)
          row.click_at(last + 1, fitted).should be_nil
        end
      end
    end
  end

  it "clips to an inset status area even during a tiny resize and keeps decisions together" do
    args = {focus: "긴 제목 · READ", hints: HintRow.conflict, live: true,
            activity: {"‖ Background", Theme.muted}, companion: Mascot::Frame.new}
    (0..120).each do |w|
      rect = Rect.new(2, 0, w, 1)
      backend = MemoryBackend.new(w + 10, 1)
      Chrome.render_status(Screen.new(backend), rect, **args)
      line = backend.row(0)
      line[0, 2].should eq("  ")
      line[rect.right..].strip.should be_empty
      line.includes?(":Overwrite").should eq(line.includes?(":Theirs"))
      next if w < 40
      line.should contain("READ")
      line.should contain("LIVE")
      line.should contain("Esc:Overwrite")
    end
  end

  it "never offers half a decision, even below the minimum terminal width" do
    row = HintRow.new(Gori::Verbs.registry, ascii: false, warning: "Not saved")
    row.add("Esc", "Overwrite", :exit)
    row.add("Ctrl+W", "Theirs", :exit, compact: "^W")
    draw_hints(row, row.required_width - 1).row(0).strip.should eq("Not saved")
    draw_hints(row, row.required_width).row(0).strip.should eq("Esc:Overwrite ^W:Theirs")
    draw_hints(row, row.width).row(0).strip.should eq("Not saved  Esc:Overwrite  Ctrl+W:Theirs")
    (1..row.width).each do |room|
      fitted = row.fit(room)
      line = draw_hints(row, room).row(0).strip
      Screen.draw_width(line).should eq(fitted.width)
      line.includes?(":Overwrite").should eq(line.includes?(":Theirs"))
    end
  end
end

describe Gori::Tui::HintRow do
  it "refreshes priority order after additions and navigation trimming" do
    h = HintRow.new
    8.times { |i| h.note("note#{i}", :secondary) }
    h.fit(5).forms.first.full?.should be_true
    h.add("x", "Go", :exit, click: :go)
    h.click_at(0, h.fit(4)).should eq(:go)
    h.navigation!
    h.fit(4).forms.size.should eq(6)
    h.click_at(0, h.fit(4)).should eq(:go)
  end

  it "uses full key width with a shortened action for drawing and clicks" do
    h = HintRow.new(ascii: false)
    h.add("한글", "Action", compact: "k", compact_action: "Go", click: :go)
    fit = h.fit(7)
    fit.width.should eq(7)
    h.click_at(6, fit).should eq(:go)
    h.click_at(7, fit).should be_nil
  end

  it "separates plain notes and shortcuts without outer padding" do
    h = HintRow.new
    h.plain.should eq("")
    h.note("메모")
    h.add("F1", "Help")
    h.plain.should eq("메모  F1:Help")
  end
end

describe Gori::Tui::HintRow do
  it "aligns wide warnings with the visible action at each width" do
    row = HintRow.new(ascii: false, warning: "확인")
    row.add("Exit", "Go", :exit, compact: "x", click: :go)
    row.add("Next", "Other", :extra, click: :next)
    row.fit(2).warning.should eq(Screen.fit("확인", 2))
    row.click_at(0, row.fit(2)).should be_nil
    row.click_at(0, row.fit(4)).should eq(:go)
    fit = row.fit(10)
    row.click_at(5, fit).should be_nil
    row.click_at(6, fit).should eq(:go)
    row.click_at(9, fit).should eq(:go)
    row.click_at(10, fit).should be_nil
  end

  it "drops the last extras before secondary hints while preserving all primary items" do
    h = HintRow.new
    5.times do |i|
      h.note("extra#{i}", :extra)
      h.note("secondary#{i}", :secondary)
      h.note("main#{i}", :primary)
    end
    h.fit(10)
    h.navigation!
    h.plain.should eq("secondary0  main0  main1  main2  main3  main4")
    h.width.should eq(h.plain.size)
    h.note("main5", :primary)
    h.navigation!
    h.plain.should eq("main0  main1  main2  main3  main4  main5")
    h.note("main6", :primary)
    h.navigation!.fit(500).forms.size.should eq(7)
  end

  it "keeps insertion order across long equal priority runs" do
    h = HintRow.new
    48.times { |i| h.note("a", i.even? ? HintRow::Priority::Primary : HintRow::Priority::Secondary) }
    h.fit(10).forms.each_with_index do |form, i|
      form.hidden?.should eq(!{0, 2, 4, 6}.includes?(i))
    end
  end
end

describe HintRow do
  it "ignores both margins, the separator and compact hint gaps" do
    hints = HintRow.new(ascii: false)
    hints.add("Escape", "Quit", :exit, compact: "q", click: :quit)
    hints.add("Return", "Open", :essential, compact: "o", click: :open)
    [13, 14, 50].each do |room|
      fit = hints.fit(room)
      gap_at = room > 14 ? 11 : 6
      hints.click_at(-1, fit).should be_nil
      hints.click_at(0, fit).should eq(:quit)
      hints.click_at(gap_at - 1, fit).should eq(:quit)
      hints.click_at(gap_at, fit).should be_nil
      hints.click_at(gap_at + fit.gap, fit).should eq(:open)
      hints.click_at(fit.width - 1, fit).should eq(:open)
      hints.click_at(fit.width, fit).should be_nil
    end
  end

  it "keeps a warning out of the plain projection with wide keys and notes" do
    hints = HintRow.new(ascii: false, warning: "알림")
    hints.plain.should be_empty
    hints.add("↵", "선택")
    hints.note("e\u0301")
    hints.add("X", "")
    hints.plain.should eq("↵:선택  e\u0301  X:")
  end

  it "clips a shortcut separator at either edge without shifting its action" do
    hints = HintRow.new
    hints.add("F1", "Help")
    output = MemoryBackend.new(5, 2)
    screen = Screen.new(output)
    hints.draw(screen, -3, 0, 20)
    hints.draw(screen, 2, 1, 20)
    output.row(0).should eq("Help ")
    output.row(1).should eq("  F1:")
    output.fg_at(4, 1).should eq(Theme.muted)
  end
end

describe HintRow do
  it "keeps plain text and full-width layout in sync with later actions" do
    row = HintRow.new(ascii: false)
    row.add("Esc", "Close", :exit)
    row.plain.should eq("Esc:Close")
    6.times { |i| row.add(i.to_s, "Extra", :extra) }
    row.plain.should contain("5:Extra")
    row.navigation!
    row.plain.should_not contain("5:Extra")
    output = draw_hints(row, row.width)
    output.row(0).rstrip.should eq(row.plain)
  end
end
