require "../support/tui_contract"

include Gori::Tui

private def with_sidebars(*ids : String, &)
  previous = Gori::Settings.subtab_sidebars
  begin
    Gori::Settings.subtab_sidebars = ids.to_a.to_set
    yield
  ensure
    Gori::Settings.subtab_sidebars = previous
  end
end

describe TabsOverlay do
  it "edits by tab identity, keeps the live layout until save and supports reset and discard" do
    with_sidebars("notes") do
      editor = TabsOverlay.new
      original = editor.to_prefs
      editor.set_selected(original.index! { |t| t[0] == "repeater" })
      editor.handle_key(TuiContract.alt('l'))
      editor.unsaved?.should be_false
      editor.handle_key(TuiContract.key(:right))
      editor.sidebars.should eq(Set{"notes", "repeater"})
      editor.to_prefs.should eq(original)
      editor.save_bar?.should be_false
      editor.unsaved?.should be_true
      editor.handle_key(TuiContract.key(:escape)).should eq(:stay)
      editor.handle_key(TuiContract.key(:escape)).should eq(:cancel)
      Gori::Settings.subtab_sidebars.should eq(Set{"notes"})
      editor.reset
      editor.unsaved?.should be_false
      editor.set_selected(original.index! { |t| t[0] == "notes" })
      editor.move_selected(-1)
      editor.save_bar?.should be_true
      editor.handle_key(TuiContract.plain('h'))
      editor.sidebars.should be_empty
      editor.handle_key(TuiContract.plain('l'))
      editor.sidebars.should eq(Set{"notes"})
      editor.reset_to_defaults
      editor.save_bar?.should be_true
      editor.sidebars.should be_empty
      editor.unsaved?.should be_true
    end
  end

  it "keeps the temporary Project fallback off the persisted bar on a layout-only save" do
    original = Gori::Settings.tab_prefs
    begin
      Gori::Settings.tab_prefs = Chrome::TABS.map { |(id, _)| {id.to_s, id == :evidence} }
      with_sidebars("notes") do
        editor = TabsOverlay.new(false)
        editor.to_prefs.first.should eq({"project", true})
        editor.handle_key(TuiContract.key(:right))
        editor.unsaved?.should be_true
        editor.save_bar?.should be_false
        editor.reset_to_defaults
        editor.save_bar?.should be_true
        editor.reset
        editor.save_bar?.should be_false
      end
    ensure
      Gori::Settings.tab_prefs = original
    end
  end

  it "draws a clickable layout column only on tabs with sub-tabs" do
    with_sidebars("notes") do
      editor = TabsOverlay.new
      area = Rect.new(0, 0, 80, 40)
      box = editor.overlay_box(area).not_nil!
      backend = MemoryBackend.new(area.w, area.h)
      editor.render(Screen.new(backend), area)
      {"History", "Repeater"}.each do |title|
        y = (box.y...box.bottom).find! { |i| backend.row(i).includes?(title) }
        editor.handle_click(area, box.right - 5, y)
      end
      editor.sidebars.should eq(Set{"notes", "repeater"})
      editor.render(Screen.new(backend), area)
      backend.grid.count(&.join.includes?("Sidebar")).should eq(2)
    end
  end
end

describe SubtabSidebar do
  it "keeps the active row visible and hit-tests absolute indices after filtering and scrolling" do
    with_sidebars("repeater") do
      area = Rect.new(2, 3, 120, 5)
      bar = SubtabSidebar.layout(:repeater, area).not_nil!
      labels = (1..10).map { |n| "#{n}:GET /long/이름/last #tag#{Chrome::CHIP_STATUS_SEP}200" }
      backend = MemoryBackend.new(130, 10)
      hidden = Set{0, 2, 4}
      start = bar.render(Screen.new(backend), labels, 9, true, 0, hidden, find: true, marked: Set{9})
      start.should eq(3)
      backend.row(3).should contain("⌕ Sub-tabs")
      backend.grid[3][bar.rect.right - 1].should eq('┬')
      (bar.rect.y...bar.rect.bottom).each do |y|
        (bar.rect.x...bar.rect.right).each do |x|
          backend.bg_at(x, y).should eq(Theme.bg) unless backend.cont_grid[y][x]
        end
      end
      backend.fg_at(bar.rect.right - 1, 7).should eq(Theme.focus_gold)
      backend.row(7).should contain("10:")
      backend.row(7).should contain("200")
      backend.fg_at(3, 7).should eq(Theme.focus_gold)
      backend.row(7)[2].should eq(Chrome::MARK)
      bar.index_at(3, 3, 10, 9, start, hidden).should be_nil
      bar.index_at(3, 4, 10, 9, start, hidden).should eq(6)
      bar.index_at(3, 7, 10, 9, start, hidden).should eq(9)
      bar.index_at(bar.content.x, 7, 10, 9, start, hidden).should be_nil
      bar.index_at(3, 4, 10, 9, start, (0...10).to_set).should be_nil
    end
  end

  it "uses the same geometry for rendering and pointer input, falling back only while cramped" do
    with_sidebars("notes") do
      {Rect.new(1, 2, 120, 30), Rect.new(1, 2, 70, 30), Rect.new(1, 2, 120, 6)}.each do |area|
        screen = Screen.new(MemoryBackend.new(128, 40))
        inner = area.inset(1, 1)
        expected = BodyChrome.content_rect(area, tab: :notes, strip: true)
        BodyChrome.framed_body(screen, area, false, true, ["1:note"], 0, tab: :notes) do |content|
          content.should eq(expected)
          (content.x > inner.x).should eq(area.w == 120 && area.h == 30)
        end
        SubtabSidebar.layout(:decoder, inner).should be_nil
      end
      Gori::Settings.subtab_sidebars.should eq(Set{"notes"})
    end
  end

  it "matches the real controllers and leaves empty sessions and ordinary tools alone" do
    with_sidebars(*Chrome::SUBTAB_TABS.map(&.to_s)) do
      TuiContract.with_session do |session|
        TuiContract.each_controller(session) do |ctl, _host|
          next unless Chrome::TABS.any? { |entry| entry[0] == ctl.tab }
          enabled = Chrome::SUBTAB_TABS.includes?(ctl.tab)
          enabled.should eq(!ctl.subtab_labels.nil? || ctl.tab == :rewriter), ctl.tab.to_s
          screen = TuiContract.render(ctl, :subtabs)
          screen.grid.first(2).any?(&.join.includes?("Sub-tabs")).should eq(ctl.subtab_strip_shown? || ctl.tab == :rewriter), ctl.tab.to_s
        end
      end
    end
  end

  it "keeps Project and Rewriter page clicks out of the underlying panes" do
    with_sidebars("project", "rewriter") do
      TuiContract.with_session do |session|
        area = Rect.new(2, 4, 96, 32)
        view = ProjectView.new(session.scope, Gori::HostOverrides.load(session.store))
        view.render(Screen.new(MemoryBackend.new(100, 40)), area)
        view.strip_chip_at(area, 3, 6).should eq(:scope)
        view.pane_at(area, 3, 5).should eq(:desc)
        view.pane_at(area, 30, 4).should eq(:overview)
        view.desc_card_rect(area).not_nil!.x.should be > area.x

        rewriter = RewriterView.new
        rewriter.sub_at(area, 3, 6, :rules).should eq(:extract)
        rewriter.pane_at(area, 3, 6).should be_nil
        rewriter.pane_at(area, 30, 4).should eq(:list)
      end
    end
  end

  it "rotates only unmodified directions and leaves command chords to the keymap" do
    {'h' => :menu, 'j' => :next, 'k' => :previous, 'l' => :body}.each do |letter, motion|
      Runner.subtab_motion(TuiContract.plain(letter), true).should eq(motion)
      Runner.subtab_motion(TuiContract.ctrl(letter), true).should be_nil
      Runner.subtab_motion(TuiContract.alt(letter), true).should be_nil
    end
    Runner.subtab_motion(TuiContract.key(:up), true).should eq(:previous)
    Runner.subtab_motion(TuiContract.key(:down), true).should eq(:next)
    Runner.subtab_motion(TuiContract.key(:left), true).should eq(:menu)
    Runner.subtab_motion(TuiContract.key(:right), true).should eq(:body)
    Runner.subtab_motion(TuiContract.key(:down), false).should eq(:body)
    Runner.subtab_motion(TuiContract.key(:left), false).should eq(:previous_or_find)
  end
end

# Exercise the actual wheel path and controller transitions without opening a terminal.
private class SidebarRunner < Runner
  def attach(controller : TabController, @focus : Symbol) : Nil
    @active_tab = controller.tab
    @tabs = {@active_tab => controller.as(TabController)}
    @overlay = OverlayKind::None
    resize(120)
  end

  def resize(width : Int32) : Nil
    @backend = MemoryBackend.new(width, 32)
  end

  def wheel(dir : Int32, search : Bool = false) : Nil
    @search_open = search
    handle_wheel(Layout.compute(120, 32), 6, 8, dir)
  end

  def mouse(x : Int32, y : Int32) : Nil
    handle_mouse(Termisu::Event::Mouse.new(x + 1, y + 1, :left))
  end

  # Exercise the shell's capture gate with the real Notes badge as the target.
  # Avoid opening unrelated overlays through the fake host.
  private def press_left(layout : Layout, mx : Int32, my : Int32) : Nil
    return if layout.menu.contains?(mx, my)
    @tabs[@active_tab].as(NotesController).handle_click(layout.body, mx, my)
  end

  private def handle_right_click(layout : Layout, mx : Int32, my : Int32) : Nil
    raise "unexpected right click"
  end

  def filter_key(key : Termisu::Event::Key) : Nil
    handle_strip_filter_key(key).should be_true
  end

  def draw(width : Int32, height : Int32) : MemoryBackend
    backend = MemoryBackend.new(width, height)
    @backend = backend
    screen = Screen.new(backend)
    screen.scrollbars = @scrollbars = Scrollbars.new
    render_body(screen, Layout.compute(width, height).body)
    @scroll_layer = scroll_layer
    backend
  end

  def find_stop : Nil
    step_left_or_find
  end

  def next_row : Nil
    move_subtab(1)
  end
end

describe "sidebar input ownership" do
  it "does not redirect typing or a pending search, but lets the focused list switch notes" do
    with_sidebars("notes") do
      TuiContract.with_session do |session|
        notes = NotesController.new(FakeHost.new(session))
        notes.view.new_note
        notes.view.enter_insert!
        runner = SidebarRunner.allocate
        runner.attach(notes, :body)
        runner.wheel(-1)
        notes.subtab_index.should eq(1)
        runner.attach(notes, :subtabs)
        runner.wheel(-1, search: true)
        notes.subtab_index.should eq(1)
        runner.wheel(-1)
        notes.subtab_index.should eq(0)
      end
    end
  end

  it "preserves an in-progress Project Env row even when scrolling away and back" do
    with_sidebars("project") do
      TuiContract.with_session do |session|
        project = ProjectController.new(FakeHost.new(session))
        project.view.focus_pane(:env)
        project.view.env_add_start
        runner = SidebarRunner.allocate
        runner.attach(project, :body)
        runner.wheel(-1)
        runner.wheel(1)
        project.view.env_adding?.should be_true
      end
    end
  end

  it "does not revive the horizontal find stop after moving in a wider sidebar" do
    with_sidebars("notes") do
      TuiContract.with_session do |session|
        notes = NotesController.new(FakeHost.new(session))
        notes.view.new_note
        notes.jump_subtab(0)
        runner = SidebarRunner.allocate
        runner.attach(notes, :subtabs)
        runner.resize(68)
        runner.find_stop
        runner.subtab_find_focused?.should be_true
        runner.resize(120)
        runner.next_row
        notes.subtab_index.should eq(1)
        runner.resize(68)
        runner.subtab_find_focused?.should be_false
      end
    end
  end

  it "keeps filter input out of Notes INS and ignores body clicks until Enter" do
    {false, true}.each do |sidebar|
      with_sidebars(sidebar ? "notes" : "project") do
        TuiContract.with_session do |session|
          notes = NotesController.new(FakeHost.new(session))
          notes.view.set_current_text("Alpha")
          notes.view.new_note
          notes.view.set_current_text("Beta")
          runner = SidebarRunner.allocate
          runner.attach(notes, :subtabs)
          runner.subtab_filter_open
          runner.filter_key(TuiContract.plain('A'))
          runner.filter_key(TuiContract.plain('l'))
          backend = runner.draw(120, 32)
          row = (0...32).find! { |y| backend.row(y).includes?("READ") }
          x = backend.row(row).index!("READ") + 1
          runner.mouse(x, row)
          runner.focus.should eq(:subtabs)
          notes.view.insert_mode?.should be_false
          runner.filter_key(TuiContract.key(:enter))
          notes.view.current_text.should eq("Alpha")
          notes.view.insert_mode?.should be_false
          editor = runner.draw(120, 32)
          text_y = (0...32).find! { |y| editor.row(y).includes?("READ") }
          runner.mouse(x, text_y)
          notes.view.insert_mode?.should be_true
          runner.subtab_filter_open
          runner.filter_key(TuiContract.plain('a'))
          runner.mouse(5, Layout.compute(120, 32).menu.y)
          notes.subtab_filter_editing?.should be_false
          notes.subtab_hidden.should be_nil
        end
      end
    end
  end

  it "clears the old find stop when a sidebar filter selects another note" do
    with_sidebars("notes") do
      TuiContract.with_session do |session|
        notes = NotesController.new(FakeHost.new(session))
        notes.view.set_current_text("Alpha")
        notes.view.new_note
        notes.view.set_current_text("Beta")
        notes.jump_subtab(0)
        runner = SidebarRunner.allocate
        runner.attach(notes, :subtabs)
        runner.resize(68)
        runner.find_stop
        runner.subtab_find_focused?.should be_true
        runner.draw(120, 32)
        runner.subtab_filter_open
        runner.filter_key(TuiContract.plain('B'))
        runner.filter_key(TuiContract.key(:enter))
        notes.subtab_index.should eq(1)
        runner.resize(68)
        runner.subtab_find_focused?.should be_false
      end
    end
  end

  it "maps rail clicks and thumb drags across hidden rows" do
    with_sidebars("notes") do
      bar = SubtabSidebar.layout(:notes, Rect.new(2, 3, 120, 5)).not_nil!
      screen = Screen.new(MemoryBackend.new(128, 10))
      bars = Scrollbars.new
      screen.scrollbars = bars
      picked = [] of {Int32, Int32}
      screen.on_subtab_seek = ->(idx : Int32, top : Int32) { picked << {idx, top}; nil }
      bar.render(screen, Array.new(12, "note"), 11, true, 0, Set{0, 2, 6, 10})
      x = bar.rect.right - 1
      bars.press(x, 4) { fail "unexpected native click" }.should be_true
      picked.should eq([{1, 0}])
      bars.press(x, 7) { fail "unexpected native click" }.should be_true
      bars.drag(4).should be_true
      bars.drag(6).should be_true
      bars.drag(7).should be_true
      picked.should eq([{1, 0}, {1, 0}, {7, 2}, {11, 4}])
    end
  end

  it "keeps dirty Env and Hosts rows focused through reselect, jump, wheel and Scope" do
    with_sidebars("project") do
      TuiContract.with_session do |session|
        host = FakeHost.new(session)
        ctl = ProjectController.new(host)
        area = Rect.new(2, 4, 116, 26)
        {:env, :overrides}.each do |pane|
          ctl.view.focus_pane(pane)
          pane == :env ? ctl.view.env_add_start : ctl.view.ov_add_start
          ctl.handle_body_key(TuiContract.plain('a'))
          ctl.handle_click(area, 5, area.y + ctl.subtab_index + 1)
          host.focus_requests.should be_empty
          ctl.handle_click(area, 5, area.y + 1)
          ctl.move_subtab(-1)
          ctl.focus_scope
          ctl.view.pane.should eq(pane)
          ctl.view.inline_edit_dirty?.should be_true
          ctl.handle_body_key(TuiContract.key(:escape))
          ctl.move_subtab(-1)
          ctl.view.pane.should_not eq(pane)
        end
      end
    end
  end

  it "shows Project description edits down to one row and hit-tests the same text" do
    with_sidebars("project") do
      TuiContract.with_session do |session|
        ctl = ProjectController.new(FakeHost.new(session))
        ctl.view.enter_desc_insert!
        ctl.view.insert('z')
        {60, 120}.each do |width|
          (1..10).each do |height|
            rect = Rect.new(0, 0, width, height)
            backend = MemoryBackend.new(width, height)
            ctl.render_body(Screen.new(backend), rect, :body)
            card = ctl.view.desc_card_rect(rect).not_nil!
            inner = ctl.view.desc_inner(card)
            inner.h.should be > 0
            backend.row(inner.y).should contain("z")
            ctl.view.pane_at(rect, inner.x, inner.y).should eq(:desc)
            ctl.handle_click(rect, inner.x, inner.y)
            ctl.view.desc_insert_mode?.should be_true
          end
        end
      end
    end
  end

  it "keeps Rewriter page targets fixed while editing the Rules filter" do
    with_sidebars("rewriter") do
      TuiContract.with_session do |session|
        {5, 24}.each do |height|
          ctl = RewriterController.new(FakeHost.new(session))
          area = Rect.new(0, 0, 120, height)
          backend = MemoryBackend.new(120, height)
          ctl.@filter.start
          ctl.render_body(Screen.new(backend), area, :body)
          backend.row(0).should contain("Sub-tabs")
          backend.row(0).should contain("filter")
          backend.row(2).should contain("Extract")
          backend.bg_at(1, height - 1).should eq(Theme.bg)
          ctl.handle_wheel_at(3, 5, 2, area)
          ctl.list_filter_editing?.should be_true
          2.times { ctl.handle_click(area, 5, 2) }
          ctl.@sub.should eq(:extract)
        end
      end
    end
  end
end
