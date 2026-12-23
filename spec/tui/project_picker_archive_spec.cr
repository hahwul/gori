require "../spec_helper"
require "../support/memory_backend"
require "../support/scripted_terminal"

private class ArchiveProjectPicker < Gori::Tui::ProjectPicker
  property? fail_list_refresh = false

  def initialize(registry : Gori::ProjectRegistry)
    super(ScriptedTerminal.allocate, registry)
    @memory = MemoryBackend.new(120, 34)
    @backend = @memory
  end

  def review(path : String) : Nil
    prepare_archive_import(path)
  end

  def open_archive_path(kind : Symbol, project : Gori::Project) : Nil
    kind == :import ? start_archive_import : start_archive_export(project)
  end

  def archive_path : String?
    @archive_import_overlay.try(&.path) || @archive_export_overlay.try(&.path)
  end

  def frame : MemoryBackend
    render
    @memory
  end

  def mode : Symbol
    @mode
  end

  def feed(event : Termisu::Event::Any) : Gori::Project | Symbol?
    handle_event(event)
  end

  def resize(w : Int32, h : Int32) : Nil
    @memory = MemoryBackend.new(w, h)
    @backend = @memory
    feed(Termisu::Event::Resize.new(w, h))
  end

  def close : Nil
    close_archive_import
    close_archive_export
  end

  private def reload_projects : Nil
    raise IO::Error.new("registry unavailable") if fail_list_refresh?
    super
  end
end

private def with_picker_archive(&)
  root = File.tempname("gori-picker-archive")
  source = Gori::ProjectRegistry.new(File.join(root, "source")).create("Review demo")
  snapshot = Gori::ProjectArchive.prepare_export(source)
  begin
    path = snapshot.write(File.join(root, "review.gori"))
    registry = Gori::ProjectRegistry.new(File.join(root, "target"))
    registry.create("Existing project")
    picker = ArchiveProjectPicker.new(registry)
    begin
      yield picker, path, registry
    ensure
      picker.close
    end
  ensure
    snapshot.close
    FileUtils.rm_rf(root)
  end
end

private def approve_picker_archive : Termisu::Event::Key
  Termisu::Event::Key.new(Termisu::Input::Key::LowerY, char: 'y')
end

describe "project archive review and import in ProjectPicker" do
  [:import, :export].each do |kind|
    it "preserves the #{kind} path when a click lands while the card is hidden" do
      with_picker_archive do |picker, _path, registry|
        picker.open_archive_path(kind, registry.list.first)
        picker.frame
        initial = picker.archive_path.not_nil!
        picker.feed(Termisu::Event::Key.new(Termisu::Input::Key::LowerX, char: 'x'))
        draft = picker.archive_path.not_nil!
        draft.should eq("#{initial}x")
        mode = picker.mode

        click = Termisu::Event::Mouse.new(1, 1, :left)
        picker.resize(41, 15)
        picker.feed(click)
        picker.mode.should eq(mode)

        picker.resize(120, 34)
        picker.frame
        picker.archive_path.should eq(draft)
        picker.feed(click)
        picker.mode.should eq(:list)
      end
    end
  end

  it "returns to the list and opens the imported project with a mouse click" do
    with_picker_archive do |picker, path, registry|
      picker.review(path)
      picker.frame.contains?("IMPORT PROJECT").should be_true
      picker.feed(approve_picker_archive)
      picker.feed(Termisu::Event::Key.new(Termisu::Input::Key::Enter))
      registry.list.map(&.name).should contain("Review demo")

      frame = picker.frame
      frame.contains?("Importing project …").should be_false
      w, h = frame.size
      box, _ = Gori::Tui::ProjectPicker.card_metrics(w, h)
      row = (box.y + 5...box.bottom - 1).find! { |y| frame.row(y).includes?("Review demo") }
      project = picker.feed(Termisu::Event::Mouse.new(box.x + 4, row + 1, :left)).as(Gori::Project)
      project.name.should eq("Review demo")
    end
  end

  it "waits for the full archive disclosure to fit again after a resize" do
    with_picker_archive do |picker, path, _registry|
      picker.review(path)
      picker.frame.contains?("IMPORT PROJECT").should be_true
      picker.resize(40, 13)
      # The answer can arrive before the picker has redrawn for the new size.
      picker.feed(approve_picker_archive)

      picker.mode.should eq(:confirm)
      picker.frame.contains?("resize to review the archive").should be_true
      picker.resize(120, 34)
      picker.frame
      picker.feed(approve_picker_archive)
      picker.frame.contains?("Name the new project").should be_true
    end
  end

  it "reports a successful import when refreshing the list fails afterwards" do
    with_picker_archive do |picker, path, registry|
      picker.review(path)
      picker.frame
      picker.feed(approve_picker_archive)
      picker.fail_list_refresh = true
      picker.feed(Termisu::Event::Key.new(Termisu::Input::Key::Enter))

      registry.list.map(&.name).should contain("Review demo")
      picker.mode.should eq(:list)
      picker.frame.contains?("could not refresh the project list").should be_true
    end
  end
end

# Pin the picker entry points that dispatch through the archive overlays.

private def picker_archive_code(*parts : String) : String
  File.read(File.join(__DIR__, "..", "..", "src", "gori", *parts))
    .lines.reject(&.lstrip.starts_with?('#')).join('\n')
end

private def picker_archive_method(source : String, name : String) : String
  source[/(private )?def #{Regex.escape(name)}\b.*?\n    end/m].not_nil!
end

describe "project archive modes in ProjectPicker" do
  it "routes key, preedit, click, wheel, rendering and shutdown through their own overlays" do
    source = picker_archive_code("tui", "project_picker.cr")
    event = picker_archive_method(source, "dispatch_event")
    event.should contain("when :archive_export_path then handle_archive_export_path(ev)")
    event.should contain("when :archive_import_path then handle_archive_import_path(ev)")
    event.should contain("when :archive_import_name then handle_archive_import_name(ev)")
    event.should contain("@archive_export_overlay.try { |ov| ov.set_preedit(ev.text) if overlay_visible?(ov) }")
    event.should contain("@archive_import_overlay.try { |ov| ov.set_preedit(ev.text) if overlay_visible?(ov) }")
    event.should contain("@archive_name_overlay.try(&.set_preedit(ev.text))")
    run = picker_archive_method(source, "run")
    run.should contain("@prepared_export.try(&.close)")
    run.should contain("@prepared_import.try(&.close)")

    picker_archive_method(source, "handle_picker_mouse").should contain(
      "when :archive_import_path then handle_archive_import_click(")
    name_click = picker_archive_method(source, "handle_archive_name_click")
    name_click.should contain("if outcome == :cancel")
    name_click.should contain("close_archive_import")
    name_click.should contain("@mode = :list")
    wheel = picker_archive_method(source, "picker_wheel")
    wheel.should match(/when :archive_export_path\s+then move_visible_overlay\(@archive_export_overlay, delta\)/)
    wheel.should match(/when :archive_import_path\s+then move_visible_overlay\(@archive_import_overlay, delta\)/)
    render = picker_archive_method(source, "render")
    render.should contain("render_archive_overlay(screen, w, h)")
    archive_render = picker_archive_method(source, "render_archive_overlay")
    archive_render.should contain("when :archive_export_path then @archive_export_overlay")
    archive_render.should contain("when :archive_import_path then @archive_import_overlay")
    archive_render.should contain("when :archive_import_name then @archive_name_overlay")
    archive_render.should contain("card.render(screen, area)")
    archive_render.should contain("card.shortcut_hints")
  end

  # The card refuses to open unless the whole disclosure shows, so a sentence added to it can take
  # the import away from a default terminal.
  it "shows the whole disclosure of an ordinary project in an 80x24 window" do
    inventory = Gori::ProjectArchive::Inventory.new(flows: 12_345_i64, session_slots: 2, env_vars: 3,
      upstream_credentials: true, disabled_pipe_rules: 1, disabled_exec_probe_rules: 0, disabled_body_file_stubs: 0,
      reset_network_settings: 2, reset_host_overrides: 1, reset_global_overrides: 0, disabled_auto_refresh_slots: 1,
      reset_probe_mode: nil, exec_repeaters: 0, exec_fuzz_templates: 0, exec_decoder_tabs: 0, exec_env_vars: 0,
      local_file_paths: ["/Users/tester/lists/raft-medium-words.txt"],
      reset_grpc_descriptors: false, kept_rewriter_rules: 4, kept_extract_rules: 2, redaction_off: true,
      redaction_active: "client-report", redaction_profiles: 2)
    disclosure = Gori::ProjectArchive.disclosure(inventory)
    imported = Gori::ProjectArchive.disclosure(inventory.copy_with(imported_description: true))
    imported.should contain("Its project description comes along")
    {"Import archive \"client-web-app\"?\n#{imported}",
     "#{disclosure}\nReplace the existing file at /Users/tester/Documents/client-web-app.gori?"}.each do |text|
      Gori::Tui::ConfirmDialog.new("PROJECT", text, confirm_label: "continue", cancel_label: "cancel", danger: false)
        .message_fits?(Gori::Tui::Rect.new(0, 0, 80, 24)).should be_true
    end
    disclosure.should_not contain(" 0 ")
  end

  it "requires review before writing or importing and releases staged state on cancel" do
    source = picker_archive_code("tui", "project_picker.cr")
    prepare_export = picker_archive_method(source, "prepare_archive_export")
    prepare_export.should contain("ProjectArchive.disclosure(prepared.inventory)")
    prepare_export.should contain("@confirm_kind = :archive_export")
    prepare_export.should contain("dialog.message_fits?")
    prepare_export.should match(/prepared\.close\n\s+close_archive_export\n\s+@mode = :list\n\s+set_flash\("window too small to review a project export/)
    prepare_export.should match(/prepared = ProjectArchive\.prepare_export\(project\)\n\s+@prepared_export = prepared\n\s+destination_note =/)
    prepare_import = picker_archive_method(source, "prepare_archive_import")
    prepare_import.should contain("ProjectArchive.disclosure(prepared.inventory)")
    prepare_import.should contain("@confirm_kind = :archive_import_review")
    prepare_import.should contain("dialog.message_fits?")
    prepare_import.should match(/prepared\.close\n\s+close_archive_import\n\s+@mode = :list\n\s+set_flash\("window too small to review a project archive/)
    prepare_import.should match(/prepared = ProjectArchive\.prepare_import\(.*\)\n\s+@prepared_import = prepared\n\s+dialog = ConfirmDialog\.new/)

    cancel = picker_archive_method(source, "cancel_confirm")
    cancel.should contain("close_archive_export if @confirm_kind == :archive_export")
    cancel.should contain("close_archive_import if @confirm_kind == :archive_import_review")
    picker_archive_method(source, "close_archive_import").should contain("@prepared_import.try(&.close)")
  end

  it "ignores non-Escape keys and wheel events on hidden archive overlays" do
    source = picker_archive_code("tui", "project_picker.cr")
    picker_archive_method(source, "handle_archive_export_path").should contain("unless overlay_visible?(overlay)")
    picker_archive_method(source, "handle_archive_import_path").should contain("unless overlay_visible?(overlay)")
    # At 42x24 ProjectPicker fits (min 40x13), while ExportOverlay/ImportOverlay need >= 44 cols.
    narrow = Gori::Tui::Rect.new(0, 0, 42, 24)
    Gori::Tui::ExportOverlay.new(:project_archive, "/tmp/demo.gori").overlay_box(narrow).should be_nil
    Gori::Tui::ImportOverlay.new(:project_archive).overlay_box(narrow).should be_nil
  end

  it "exposes import from the empty Search row and export/import from project actions" do
    source = picker_archive_code("tui", "project_picker.cr")
    source.should contain("@selected >= 3 || (@selected == 2 && query.empty?)")
    picker_archive_method(source, "open_space_menu").should contain("@selected == 2 && query.empty?")
    choose = picker_archive_method(source, "activate_space_entry")
    choose.should contain("when :archive_import")
    choose.should contain("when :archive_export")
    picker_archive_method(source, "handle_list").should contain("if space_opens_menu?")
    picker_archive_method(source, "commit_archive_import").should contain("@project_query.set(\"\")")
  end

  # A refused import (the name exists) keeps the name card up to fix in place, so the reason
  # has to be ON the card: the list's flash row is not drawn while it is.
  it "puts a refused import's reason on the name card it leaves open" do
    commit = picker_archive_method(picker_archive_code("tui", "project_picker.cr"), "commit_archive_import")
    commit.should match(/@mode = :archive_import_name\n\s+overlay\.error = "import failed: #\{ex\.message\}"/)
    ov = Gori::Tui::NamePromptOverlay.new("IMPORT PROJECT", "Archive reviewed. Name the new project.",
      initial: "demo", action: "import", noun: "project name")
    ov.error = %(import failed: project "demo" already exists — choose another name)
    backend = MemoryBackend.new(120, 34)
    ov.render(Gori::Tui::Screen.new(backend), Gori::Tui::Rect.new(0, 0, 120, 34))
    backend.contains?("already exists — choose another name").should be_true
    backend.contains?("Archive reviewed. Name the new project.").should be_true # not cut
  end
end

describe "Gori::Tui::ProjectPicker.export_base_dir" do
  # `Dir.current` raises once the launch directory is gone, and the Export default path read it
  # unguarded: one keypress exited gori.
  it "falls back to the home directory when the working directory was deleted" do
    posix_only!("removing the working directory")
    here = Dir.current
    gone = File.tempname("gori-deleted-cwd")
    Dir.mkdir_p(gone)
    begin
      Dir.cd(gone)
      Dir.delete(gone)
      Gori::Tui::ProjectPicker.export_base_dir.should eq(Path.home.to_s)
    ensure
      Dir.cd(here)
    end
    Gori::Tui::ProjectPicker.export_base_dir.should eq(here)
  end
end
