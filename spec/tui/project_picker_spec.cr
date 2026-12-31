require "../spec_helper"
require "../support/wallpapers"
require "../support/memory_backend"
require "../support/scripted_terminal"

include Gori::Tui

describe "ProjectPicker.initial_selection" do
  it "opens on the most recently used project when one exists" do
    ProjectPicker.initial_selection(2).should eq(3) # below New / Temp / Search
  end

  it "opens on + New project when there is nothing to reopen" do
    ProjectPicker.initial_selection(0).should eq(0)
  end
end

private class ResizedProjectPicker < ProjectPicker
  def initialize(registry : Gori::ProjectRegistry, width : Int32, height : Int32)
    super(ScriptedTerminal.allocate, registry)
    resize(width, height)
  end

  def resize(width : Int32, height : Int32) : Nil
    @backend = MemoryBackend.new(width, height)
  end

  def confirm_compress(project : Gori::Project, &) : Nil
    start_compress(project)
    request_compress(@compact.not_nil!)
    yield
    commit_compress
  end

  def settled_frame(tick = 0) : MemoryBackend
    @art_frame = ART_ANIM_DONE
    @star_frame = tick
    render
    @backend.as(MemoryBackend)
  end

  def screen_text : String
    @backend.as(MemoryBackend).grid.map(&.join).join('\n')
  end

  def toggle_search : Nil
    @search ? close_global_search : open_global_search
  end

  def browse_and_close : Nil
    @preferences.open_default
    "/picker wallpaper".each_char { |c| handle_preferences(Termisu::Event::Key.new(Termisu::Input::Key.from_char(c), char: c)) }
    handle_preferences(Termisu::Event::Key.new(Termisu::Input::Key::Enter))
    handle_preferences(Termisu::Event::Key.new(Termisu::Input::Key::Space, char: ' '))
    2.times { handle_preferences(Termisu::Event::Key.new(Termisu::Input::Key::Escape)) }
  end

  private def start_update_check : Nil
  end
end

describe "ProjectPicker behind Search All Projects" do
  it "skips covered project probes and resumes them when the list is visible" do
    root = File.tempname("gori-picker-covered")
    begin
      registry = Gori::ProjectRegistry.new(root)
      project = registry.create("sample")
      picker = ResizedProjectPicker.new(registry, 80, 24)
      picker.toggle_search
      picker.settled_frame.contains?("SEARCH ALL PROJECTS").should be_true
      picker.resize(160, 48)
      picker.settled_frame.contains?("SEARCH ALL PROJECTS").should be_true
      picker.@running_cache.should be_empty
      picker.toggle_search
      picker.settled_frame.contains?("sample").should be_true
      picker.@running_cache.has_key?(project.dir).should be_true
    ensure
      FileUtils.rm_rf(root)
    end
  end
end

describe "ProjectPicker wallpaper selection" do
  it "switches between all six scenes without resizing or opening a project" do
    with_wallpapers do
      picker = ResizedProjectPicker.new(Gori::ProjectRegistry.new(Gori::Paths.projects_dir), 160, 48)
      screens = %w[orbit hanriver neon plum contours aurora].map do |name|
        Gori::Settings.picker_wallpaper = name
        picker.settled_frame.contains?("+ New project").should be_true
        picker.screen_text.should_not contain("✦")
        picker.screen_text
      end
      screens.uniq.size.should eq(6)
    end
  end

  it "matches a fresh field when resizing back to the same twinkle phase" do
    root = File.tempname("gori-stars-restore")
    saved = Gori::Settings.picker_wallpaper
    begin
      Gori::Settings.picker_wallpaper = "stars"
      registry = Gori::ProjectRegistry.new(root)
      picker = ResizedProjectPicker.new(registry, 80, 26)
      picker.settled_frame(39)
      picker.resize(160, 48)
      picker.settled_frame(9)
      [{80, 26}, {80, 38}, {75, 41}, {120, 32}, {80, 26}].each do |(w, h)|
        picker.resize(w, h)
        restored = picker.settled_frame(39)
        fresh = ResizedProjectPicker.new(registry, w, h).settled_frame(39)
        restored.grid.should eq(fresh.grid)
        restored.fg_grid.should eq(fresh.fg_grid)
      end
    ensure
      Gori::Settings.picker_wallpaper = saved
      FileUtils.rm_rf(root)
    end
  end

  it "caches a drawing across repaints and size changes, and refreshes after browsing" do
    with_wallpapers do |dir|
      path = File.join(dir, "cat.txt")
      File.write(path, "=^.^=")
      Gori::Settings.picker_wallpaper = "custom:cat"
      picker = ResizedProjectPicker.new(Gori::ProjectRegistry.new(Gori::Paths.projects_dir), 80, 24)
      picker.settled_frame.contains?("=^.^=").should be_true
      File.delete(path)
      100.times { picker.settled_frame.contains?("=^.^=").should be_true }
      picker.resize(40, 20)
      picker.settled_frame.contains?("=^.^=").should be_false
      picker.resize(80, 24)
      picker.settled_frame.contains?("=^.^=").should be_true
      picker.browse_and_close
      picker.settled_frame.contains?("Wallpaper file missing").should be_true
      File.write(path, "=^o^=")
      100.times { picker.settled_frame.contains?("=^o^=").should be_false }
      picker.browse_and_close
      picker.settled_frame.contains?("=^o^=").should be_true
      Gori::Settings.picker_wallpaper.should eq("custom:cat")
      Gori::Settings.picker_wallpaper = "stars"
      picker.settled_frame.contains?("=^o^=").should be_false
    end
  end

  it "defaults to twinkling stars and switches to gold and back without resizing" do
    root = File.tempname("gori-picker-wallpaper")
    saved = Gori::Settings.picker_wallpaper
    begin
      picker = ResizedProjectPicker.new(Gori::ProjectRegistry.new(root), 160, 48)
      Gori::Settings.picker_wallpaper = Gori::Settings::DEFAULT_PICKER_WALLPAPER
      stars = picker.settled_frame
      sky = picker.screen_text
      sky.should contain("✦")
      colours = stars.fg_grid.map(&.dup)
      picker.settled_frame(1 << ProjectPicker::STAR_TWINKLE_SHIFT).fg_grid.should_not eq(colours)
      picker.screen_text.should eq(sky)
      Gori::Settings.picker_wallpaper = "gold"
      picker.settled_frame.row(10)[0, 55].strip.should_not be_empty
      picker.screen_text.should_not contain("✦")
      Gori::Settings.picker_wallpaper = "stars"
      picker.settled_frame
      picker.screen_text.should eq(sky)
    ensure
      Gori::Settings.picker_wallpaper = saved
      FileUtils.rm_rf(root)
    end
  end
end

describe "ProjectPicker on a small terminal" do
  it "updates the first project's footer for composition, field navigation and tags" do
    root = File.tempname("gori-picker-new-footer")
    begin
      picker = ResizedProjectPicker.new(Gori::ProjectRegistry.new(root), 40, 24)
      enter = Termisu::Event::Key.new(Termisu::Input::Key::Enter)
      escape = Termisu::Event::Key.new(Termisu::Input::Key::Escape)
      letter = Termisu::Event::Key.new(Termisu::Input::Key::LowerA, char: 'a')
      footer = -> { picker.screen_text.lines[22] }
      steps = [enter, letter, -> do
        footer.call.should contain("Enter:Create")
        nil
      end, Termisu::Event::Preedit.new("한"), -> do
        picker.screen_text.should contain("한")
        footer.call.should contain("Enter:Next")
        nil
      end, enter, enter, -> do
        footer.call.should contain(":Create")
        footer.call.should contain(":Next")
        footer.call.should_not contain(":Complete")
        nil
      end, letter, -> do
        footer.call.should contain(":Add")
        footer.call.should contain("Esc:Cancel")
        nil
      end, enter, -> do
        footer.call.should contain(":Create")
        nil
      end, escape] of ScriptedTerminal::Step
      ScriptedTerminal.load(steps, [escape] of Termisu::Event::Any)
      picker.run.should be_nil
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "shows a resize message and waits before opening the selected project" do
    root = File.tempname("gori-picker-small")
    begin
      registry = Gori::ProjectRegistry.new(root)
      registry.create("demo")
      picker = ResizedProjectPicker.new(registry, 80, 8)
      enter = Termisu::Event::Key.new(Termisu::Input::Key::Enter)
      escape = Termisu::Event::Key.new(Termisu::Input::Key::Escape)
      resized = false
      steps = [enter, -> do
        picker.screen_text.should contain("terminal too small for the project picker")
        picker.resize(80, 13)
        resized = true
        nil
      end, enter] of ScriptedTerminal::Step
      ScriptedTerminal.load(steps, [escape] of Termisu::Event::Any)

      picker.run.try(&.name).should eq("demo")
      resized.should be_true
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "keeps both the temporary project label and save status visible at 40 columns" do
    root = File.tempname("gori-picker-narrow")
    begin
      registry = Gori::ProjectRegistry.new(root)
      picker = ResizedProjectPicker.new(registry, 40, 13)
      escape = Termisu::Event::Key.new(Termisu::Input::Key::Escape)
      ScriptedTerminal.load([] of ScriptedTerminal::Step, [escape] of Termisu::Event::Any)

      picker.run.should be_nil
      picker.screen_text.should match(/~ Temp project +not saved/)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "reserves a row for open errors beneath the project card" do
    (13..24).each do |height|
      box, rows = ProjectPicker.card_metrics(80, height)
      rows.should be >= 1
      box.bottom.should be <= height - 3
    end
  end
end

describe "ProjectPicker form editing" do
  it "deletes whole graphemes in the name, description, and rename fields" do
    root = File.tempname("gori-picker-graphemes")
    begin
      registry = Gori::ProjectRegistry.new(root)
      picker = ResizedProjectPicker.new(registry, 80, 24)
      enter = Termisu::Event::Key.new(Termisu::Input::Key::Enter)
      down = Termisu::Event::Key.new(Termisu::Input::Key::Down)
      backspace = Termisu::Event::Key.new(Termisu::Input::Key::Backspace)
      escape = Termisu::Event::Key.new(Termisu::Input::Key::Escape)
      text = ->(str : String) do
        str.chars.map { |ch| Termisu::Event::Key.new(Termisu::Input::Key.from_char(ch), char: ch).as(ScriptedTerminal::Step) }
      end
      steps = [enter] of ScriptedTerminal::Step
      steps.concat(text.call("demo🇨🇦"))
      steps.concat([backspace, down])
      steps.concat(text.call("noted🇨🇦"))
      steps.concat([backspace, down, enter])
      ScriptedTerminal.load(steps, [escape] of Termisu::Event::Any)
      created = picker.run.not_nil!
      created.name.should eq("demo")
      store = Gori::Store.open(created.db_path)
      begin
        store.setting(Gori::Project::DESCRIPTION_KEY).should eq("noted")
      ensure
        store.close
      end

      picker = ResizedProjectPicker.new(registry, 80, 24)
      space = Termisu::Event::Key.new(Termisu::Input::Key::Space)
      rename = Termisu::Event::Key.new(Termisu::Input::Key::LowerE, char: 'e')
      steps = [space, rename] of ScriptedTerminal::Step
      steps.concat(text.call("2🇨🇦"))
      steps.concat([backspace, enter, enter])
      ScriptedTerminal.load(steps, [escape] of Termisu::Event::Any)
      picker.run.not_nil!.name.should eq("demo2")
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "returns to the missing name when submitting from tags" do
    root = File.tempname("gori-picker-required-name")
    begin
      registry = Gori::ProjectRegistry.new(root)
      picker = ResizedProjectPicker.new(registry, 80, 24)
      enter = Termisu::Event::Key.new(Termisu::Input::Key::Enter)
      down = Termisu::Event::Key.new(Termisu::Input::Key::Down)
      escape = Termisu::Event::Key.new(Termisu::Input::Key::Escape)
      steps = [enter, down, down, enter, -> do
        picker.screen_text.should contain("it needs at least one letter or digit")
        nil
      end] of ScriptedTerminal::Step
      "demo".each_char { |ch| steps << Termisu::Event::Key.new(Termisu::Input::Key.from_char(ch), char: ch) }
      steps << enter
      ScriptedTerminal.load(steps, [escape] of Termisu::Event::Any)
      picker.run.not_nil!.name.should eq("demo")
    ensure
      FileUtils.rm_rf(root)
    end
  end
end

# The picker re-reads the registry on a poll (`tick_registry`) and reloads only when this moves:
# a peer's create or rename does, the mtime order a capture elsewhere shuffles does not.
describe "ProjectPicker.roster" do
  it "checks a registry snapshot by directory and display name regardless of order" do
    a = Gori::Project.new("same", "/a/gori.db")
    b = Gori::Project.new("same", "/b/gori.db")
    current = ProjectPicker.roster([a, b])
    ProjectPicker.same_roster?([b, a], current).should be_true
    ProjectPicker.same_roster?([a], current).should be_false
    ProjectPicker.same_roster?([a, Gori::Project.new("changed", b.db_path)], current).should be_false
    ProjectPicker.same_roster?([a, Gori::Project.new("same", "/c/gori.db")], current).should be_false
  end

  it "moves on a create or a rename, not on a reorder" do
    a = Gori::Project.new("a", "/r/a/gori.db")
    b = Gori::Project.new("b", "/r/b/gori.db")
    ProjectPicker.roster([a, b]).should eq(ProjectPicker.roster([b, a]))
    ProjectPicker.roster([a, b]).should_not eq(ProjectPicker.roster([a]))
    ProjectPicker.roster([a, b]).should_not eq(ProjectPicker.roster([a, Gori::Project.new("b2", "/r/b/gori.db")]))
  end
end

private class CompressProjectPicker < ProjectPicker
  getter mode : Symbol

  def prepare(stats = Gori::Store::CompactStats.new(0_i64, 0_i64, 0_i64, 0_i64, 0_i64, 0_i64, 0_i64)) : CompactOverlay
    @mode = :compress
    @compact_project = Gori::Project.new("demo", File.join(GORI_TEST_HOME, "missing", "gori.db"))
    @compact = CompactOverlay.new("demo", stats)
  end

  def space_hint(free : Int64?, bytes : Int64) : String
    compression_space(free, bytes)
  end

  def retry_plan(plan : Gori::Store::CompactPlan, failure : Gori::Store::VacuumFailure) : Gori::Store::CompactPlan
    result = Gori::Store::CompactResult.new(200_i64, 200_i64, failure)
    offer_reclaim(@compact_project.not_nil!, plan, result)
    @pending_compact.not_nil!
  end

  def confirm_message : String?
    @confirm.try(&.message)
  end

  def resize(h : Int32) : Nil
    @backend = MemoryBackend.new(80, h)
  end

  def press(key : Termisu::Input::Key) : Nil
    event = Termisu::Event::Key.new(key)
    @mode == :confirm ? handle_confirm(event) : handle_compress(event)
  end

  def set_list_mode : Nil
    @mode = :list
  end

  def dispatch(ev : Termisu::Event::Any) : Gori::Project | Symbol?
    dispatch_event(ev)
  end

  def set_confirm_review(dlg : Gori::Tui::ConfirmDialog) : Nil
    @mode = :confirm
    @confirm_kind = :archive_import_review
    @confirm = dlg
  end

  def footer_confirm_hint(w : Int32, h : Int32) : String
    backend = MemoryBackend.new(w, 1)
    confirm_hint(w, h).draw_centered(Screen.new(backend), 0, w)
    backend.row(0).strip
  end
end

describe "ProjectPicker compression confirmation" do
  it "does not apply a pending plan to a replacement database at the same path" do
    root = File.tempname("gori-picker-replaced")
    registry = Gori::ProjectRegistry.new(root)
    project = registry.create("demo")
    path = project.db_path
    Gori::Store.open(path).close
    picker = ResizedProjectPicker.new(registry, 80, 24)
    picker.confirm_compress(project) do
      File.rename(path, "#{path}.old")
      File.copy("#{path}.old", path)
    end
    picker.@flash.to_s.should contain("changed")
    File.read(path).should eq(File.read("#{path}.old"))
  ensure
    FileUtils.rm_rf(root) if root
  end
end

describe "ProjectPicker compression after a resize" do
  it "keeps the plan and selection until the card is visible again" do
    picker = CompressProjectPicker.allocate
    overlay = picker.prepare
    picker.resize(10)
    picker.press(Termisu::Input::Key::Space)
    overlay.plan.response_bodies.should be_true

    # A previously selected Compress button cannot open the confirmation while hidden.
    overlay.set_selected(CompactOverlay::OPTIONS.size + 1)
    picker.press(Termisu::Input::Key::Enter)
    picker.mode.should eq(:compress)
    picker.press(Termisu::Input::Key::Up)
    overlay.on_run_row?.should be_true

    picker.resize(24)
    picker.press(Termisu::Input::Key::Enter)
    picker.mode.should eq(:confirm)
  end

  it "states the estimated size change in the confirm" do
    mb = 1_048_576_i64
    {
      {Gori::Store::CompactStats.new(mb * 1000, mb * 600, 0_i64, 0_i64, 0_i64, 0_i64, 1_i64), false,
       "Shrink 1000MB → ~400MB (−600MB)?"},
      {Gori::Store::CompactStats.new(mb * 1000, 0_i64, 0_i64, 0_i64, 0_i64, 0_i64, 1_i64, free_bytes: mb * 100), true,
       "Reclaim free space (VACUUM only): 1000MB → ~900MB (−100MB)?"},
      {Gori::Store::CompactStats.new(mb * 1000, 0_i64, 0_i64, 0_i64, 0_i64, 0_i64, 1_i64), true,
       "Reclaim free space (VACUUM only)?"},
    }.each do |stats, vacuum_only, first_line|
      picker = CompressProjectPicker.allocate
      overlay = picker.prepare(stats)
      picker.resize(24)
      if vacuum_only
        overlay.toggle # response bodies off
        overlay.set_selected(2)
        overlay.toggle # h2 frame log off
      end
      overlay.set_selected(CompactOverlay::OPTIONS.size + 1)
      picker.press(Termisu::Input::Key::Enter)
      message = picker.confirm_message.not_nil!
      message.lines.first.should eq(first_line)
      message.should contain("Free space unknown")
      message.includes?("permanently deleted").should eq(!vacuum_only)
    end
  end

  it "warns below the temporary space estimate and distinguishes an unknown volume" do
    picker = CompressProjectPicker.allocate
    picker.space_hint(199_i64, 100_i64).should eq("Low space: 199B free. Temporary files may need ~200B.")
    picker.space_hint(200_i64, 100_i64).should eq("200B free. Temporary files may need ~200B.")
    picker.space_hint(nil, Int64::MAX).should contain("Free space unknown")
  end

  it "discards every deletion option before retry and defaults to cancel" do
    picker = CompressProjectPicker.allocate
    picker.prepare
    picker.resize(24)
    plan = Gori::Store::CompactPlan.new(response_bodies: true, keep_flows: 1000)
    picker.retry_plan(plan, Gori::Store::VacuumFailure::DiskFull).removes_data?.should be_false
    message = picker.confirm_message.not_nil!
    message.should contain("permanently deleted")
    message.should contain("Free up space")
    picker.press(Termisu::Input::Key::Enter)
    picker.mode.should eq(:list)
    picker.@pending_compact.should be_nil
  end

  it "does not claim deletion or disk exhaustion after an unrelated VACUUM-only failure" do
    picker = CompressProjectPicker.allocate
    picker.prepare
    picker.retry_plan(Gori::Store::CompactPlan.new, Gori::Store::VacuumFailure::Other).removes_data?.should be_false
    message = picker.confirm_message.not_nil!
    message.should contain("Retry VACUUM only?")
    message.should_not contain("permanently deleted")
    message.should_not contain("Free up space")
  end

  it "still allows Escape while the card is hidden" do
    picker = CompressProjectPicker.allocate
    picker.prepare
    picker.resize(10)
    picker.press(Termisu::Input::Key::Escape)
    picker.mode.should eq(:list)
  end

  it "ignores Escape on a hidden list when the terminal is too small" do
    picker = CompressProjectPicker.allocate
    picker.prepare
    picker.set_list_mode
    picker.resize(10)
    picker.dispatch(Termisu::Event::Key.new(Termisu::Input::Key::Escape)).should be_nil
    picker.dispatch(Termisu::Event::Key.new(Termisu::Input::Key::LowerC, Termisu::Input::Modifier::Ctrl)).should eq(:quit)
  end

  it "shows only the cancel hint while an archive confirmation dialog is hidden by a resize" do
    picker = CompressProjectPicker.allocate
    picker.prepare
    message = (1..12).map { |i| "line #{i}" }.join('\n')
    dlg = Gori::Tui::ConfirmDialog.new("IMPORT PROJECT", message,
      confirm_label: "continue", cancel_label: "cancel", danger: false)
    picker.set_confirm_review(dlg)
    picker.footer_confirm_hint(40, 13).should eq("n/Esc:Cancel")
    picker.footer_confirm_hint(120, 34).should contain("continue")
  end
end
