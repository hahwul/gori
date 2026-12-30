require "../support/settings"
require "../support/wallpapers"
require "../../src/gori/tui/preferences_view"
require "../support/memory_backend"
require "file_utils"

include Gori::Tui

private def pkey(k : Termisu::Input::Key, char : Char? = nil) : Termisu::Event::Key
  Termisu::Event::Key.new(k, char: char)
end

private def pctrl(k : Termisu::Input::Key) : Termisu::Event::Key
  Termisu::Event::Key.new(k, Termisu::Input::Modifier::Ctrl)
end

private ESC   = Termisu::Input::Key::Escape
private DOWN  = Termisu::Input::Key::Down
private RIGHT = Termisu::Input::Key::Right

# Walk from the group strip into the first editable field of the current group.
private def into_fields(v : PreferencesView) : Nil
  v.handle_key(pkey(DOWN))
end

# The unified Preferences modal stacks several sections in one card but ↵ saves only the
# focused one — so it owns the guard against silently discarding the others, plus the
# overlay-wide chords (^P to the palette, Ctrl+, to toggle shut) every other modal has.
describe Gori::Tui::PreferencesView do
  it "closes straight away when nothing was edited" do
    v = PreferencesView.new
    v.open_default
    v.handle_key(pkey(ESC)).kind.should eq(:close)
  end

  it "warns before discarding unsaved edits, and closes on the second esc" do
    v = PreferencesView.new
    v.open_default
    into_fields(v)
    v.handle_key(pkey(RIGHT)) # flip the focused General bool → the section is now dirty
    v.dirty?.should be_true

    v.handle_key(pkey(ESC)).kind.should eq(:none) # first esc warns instead of closing
    v.handle_key(pkey(ESC)).kind.should eq(:close)
  end

  it "expires the warning after any other keystroke, so esc must warn again" do
    v = PreferencesView.new
    v.open_default
    into_fields(v)
    v.handle_key(pkey(RIGHT))
    v.handle_key(pkey(ESC)).kind.should eq(:none) # armed
    v.handle_key(pkey(DOWN))                      # …moving on disarms it
    v.handle_key(pkey(ESC)).kind.should eq(:none) # so this esc warns rather than discarding
  end

  it "keeps the focused row on screen when it is a section's opener, not a field" do
    # RESET, Hotkeys and Tabs are one-row sections. The scroll tracked their HEADER, so on a
    # card too short for the group the row itself sat below the fold: focused, invisible, and
    # ↵ on it opened FACTORY RESET.
    v = PreferencesView.new
    v.open_default
    20.times { v.handle_key(pkey(DOWN)) } # to the last row of General
    backend = MemoryBackend.new(120, 28)
    v.render(Screen.new(backend), Rect.new(0, 0, 120, 28))
    backend.contains?("Restore every setting to its factory default").should be_true
  end

  it "guards the group strip's esc/↑ close too" do
    v = PreferencesView.new
    v.open_default
    into_fields(v)
    v.handle_key(pkey(RIGHT))
    v.handle_key(pkey(Termisu::Input::Key::Up)) # back onto the strip, still dirty
    v.handle_key(pkey(ESC)).kind.should eq(:none)
    v.handle_key(pkey(ESC)).kind.should eq(:close)
  end

  it "never discards on ↑ from the strip: the warning names esc, so only esc confirms it" do
    v = PreferencesView.new
    v.open_default
    into_fields(v)
    v.handle_key(pkey(RIGHT))
    v.handle_key(pkey(Termisu::Input::Key::Up))                       # back onto the strip
    v.handle_key(pkey(Termisu::Input::Key::Up)).kind.should eq(:none) # warns
    v.handle_key(pkey(Termisu::Input::Key::Up)).kind.should eq(:none) # …and warns again
    v.dirty?.should be_true
    v.handle_key(pkey(ESC)).kind.should eq(:close) # the key the warning named
  end

  it "still closes on ↑ from the strip when nothing was edited" do
    v = PreferencesView.new
    v.open_default
    v.handle_key(pkey(Termisu::Input::Key::Up)).kind.should eq(:close)
  end

  it "reopening reloads from disk, dropping the dirty state" do
    v = PreferencesView.new
    v.open_default
    into_fields(v)
    v.handle_key(pkey(RIGHT))
    v.dirty?.should be_true
    v.open_default
    v.dirty?.should be_false
    v.handle_key(pkey(ESC)).kind.should eq(:close)
  end

  it "hands ^P to the host so the palette is reachable from the modal" do
    v = PreferencesView.new
    v.open_default
    v.handle_key(pctrl(Termisu::Input::Key::LowerP)).kind.should eq(:palette)
  end

  it "puts ^P through the same unsaved-edit guard as esc" do
    # ^P closes the modal just as surely (the host sets @overlay = :none), so skipping the
    # guard meant this one exit silently discarded pending edits at the next reload_all.
    v = PreferencesView.new
    v.open_default
    into_fields(v)
    v.handle_key(pkey(RIGHT))
    v.dirty?.should be_true

    v.handle_key(pctrl(Termisu::Input::Key::LowerP)).kind.should eq(:none) # warns first
    v.handle_key(pctrl(Termisu::Input::Key::LowerP)).kind.should eq(:palette)
  end

  it "does not report a rejected save as saved" do
    # A failed validation persists nothing, so a :saved outcome would have the host
    # live-apply — rebinding the proxy — for input that was just refused.
    v = PreferencesView.new
    v.open(:network)
    v.handle_key(pkey(DOWN)) # Bind Host -> Bind Port
    8.times { v.handle_key(pkey(Termisu::Input::Key::Backspace)) }
    "abc".each_char { |ch| v.handle_key(pkey(Termisu::Input::Key::Space, ch)) }
    v.handle_key(pkey(Termisu::Input::Key::Enter)).kind.should eq(:none)
  end

  it "still has the host apply a section whose write failed after its setters ran" do
    # The change is live in this session either way; without the apply the proxy keeps its
    # old upstream TLS policy under a footer that says "applied".
    dir = File.tempname("gori-prefs-refused")
    Dir.mkdir_p(dir)
    prev_home = ENV["GORI_HOME"]?
    prev_theme = Gori::Settings.theme
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.warning_io = nil
      Gori::Settings.reset_load_warning_guard
      File.write(Gori::Settings.path, %([{"theme":"dracula"}])) # not an object: save refuses
      Gori::Settings.load
      v = PreferencesView.new
      v.open(:network)
      v.handle_key(pkey(DOWN)) # into Bind Port, unchanged
      outcome = v.handle_key(pkey(Termisu::Input::Key::Enter))
      outcome.kind.should eq(:saved)
      outcome.message.to_s.should contain("could not save")
    ensure
      # Clear the refusal latch with a readable file, as `with_refused_save` does.
      File.write(Gori::Settings.path, %({"theme":"#{prev_theme}"}))
      Gori::Settings.load
      prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
      Gori::Settings.theme = prev_theme
      Gori::Settings.bind_port = 8070
    end
  end

  it "keeps the modal's focus and the section's focus together across ^R" do
    # `reset_to_defaults` snaps the FORM's own cursor back to field 0 while the modal keeps
    # its separate flat index, so without a re-sync the row drawn as focused and the row
    # that receives the next keystroke are different rows. Typing after ^R proves which.
    v = PreferencesView.new
    v.open(:network)
    v.handle_key(pkey(DOWN)) # Bind Host -> Bind Port
    v.handle_key(pctrl(Termisu::Input::Key::LowerR))
    v.handle_key(pkey(Termisu::Input::Key::Space, '9'))

    backend = MemoryBackend.new(100, 40)
    v.render(Screen.new(backend), Rect.new(0, 0, 100, 40))
    backend.contains?("#{Gori::Settings::DEFAULT_BIND_PORT}9").should be_true
    backend.contains?("#{Gori::Settings::DEFAULT_BIND_HOST}9").should be_false
  end

  # Display's `─ lists ─` / `─ message panes ─` / `─ window ─` rows are drawn but are not
  # targets: ↓ from the last list field lands on the first message-pane field.
  it "steps over Display's subheader rows" do
    v = PreferencesView.new
    v.open(:display)
    hint = ->(view : PreferencesView) do
      backend = MemoryBackend.new(100, 50)
      view.render(Screen.new(backend), Rect.new(0, 0, 100, 50))
      backend
    end
    b = hint.call(v)
    b.contains?("─ lists ─").should be_true
    b.contains?("newest first (default, live tail at top)").should be_true # History list order
    6.times { v.handle_key(pkey(DOWN)) }
    hint.call(v).contains?("which pane a freshly-opened History flow").should be_true # Default detail pane
  end

  it "closes on Ctrl+, — the chord that opened it" do
    v = PreferencesView.new
    v.open_default
    v.handle_key(pctrl(Termisu::Input::Key::Comma)).kind.should eq(:close)
  end

  # ^R used to fall through to silence on every OPENER row while the footer advertised it —
  # the Tabs, Theme and Hotkeys rows all HAVE a factory default, just not one this view holds
  # (there is no working copy behind an opener here, so restoring one is a disk write, which
  # is the host's to confirm and perform).
  it "hands the host a :reset for an opener row that has a factory default" do
    v = PreferencesView.new
    v.open(:tabs)
    out = v.handle_key(pctrl(Termisu::Input::Key::LowerR))
    out.kind.should eq(:reset)
    out.section.should eq(:tabs)
  end

  it "refuses, out loud, on an opener that holds the operator's own entries" do
    # Env's "default" is empty — i.e. deleting typed token values. That is the full factory
    # reset's job to offer and to warn about, not a quiet side effect of a chord.
    v = PreferencesView.new
    v.open(:env)
    v.handle_key(pctrl(Termisu::Input::Key::LowerR)).kind.should eq(:none)

    backend = MemoryBackend.new(120, 40)
    v.render(Screen.new(backend), Rect.new(0, 0, 120, 40))
    backend.contains?("nothing to restore").should be_true
  end

  it "runs the factory-reset row from ↵ and ^R alike" do
    # An :action row IS its verb, so both keys have to reach the host — a Reset row that
    # only answered ↵ would be a dead end for anyone who reached it with the advertised ^R.
    [pkey(Termisu::Input::Key::Enter), pctrl(Termisu::Input::Key::LowerR)].each do |ev|
      v = PreferencesView.new
      v.open(:reset_all)
      out = v.handle_key(ev)
      out.kind.should eq(:reset)
      out.section.should eq(:reset_all)
    end
  end

  # `reload_all` runs only in `initialize`, so after the host reset settings.json behind this
  # modal the working copies are older than the file. Left alone, ↵ on any form section writes
  # the PRE-reset values back and `apply_settings_saved` pushes them at the live proxy — and
  # `dirty?` compares against the equally stale baseline, so esc does not warn either.
  it "re-pulls every section after the host resets settings behind it" do
    prev = Gori::Settings.bind_port
    begin
      Gori::Settings.bind_port = 9191
      v = PreferencesView.new # builds its working copies from 9191
      v.open(:network)
      Gori::Settings.bind_port = Gori::Settings::DEFAULT_BIND_PORT # the host's reset

      v.reload_from_settings

      backend = MemoryBackend.new(120, 40)
      v.render(Screen.new(backend), Rect.new(0, 0, 120, 40))
      backend.contains?("9191").should be_false
      backend.contains?(Gori::Settings::DEFAULT_BIND_PORT.to_s).should be_true
      v.dirty?.should be_false
    ensure
      Gori::Settings.bind_port = prev
    end
  end

  # The group strip sits inside the card, so its inactive labels take the card's colour: the
  # strip's canvas default drew a black band hugging each one, flush to the text.
  it "draws the group strip on the card's own surface" do
    Theme.panel.should_not eq(Theme.bg) # else this example proves nothing
    v = PreferencesView.new
    v.open(:network) # focus in the body: the active pill is the receded gold, not the strip's
    area = Rect.new(0, 0, 100, 40)
    backend = MemoryBackend.new(area.w, area.h)
    v.render(Screen.new(backend), area)
    box = v.overlay_box(area)
    y = box.y + 2
    backend.row(y).includes?("Appearance").should be_true
    ((box.x + 1)...(box.right - 1)).each do |x|
      backend.bg_at(x, y).should_not eq(Theme.bg)
    end
  end

  # The cue is pinned to the card's right edge and the label is clipped to what is left. The
  # 43-character :action label used to push the cue PAST `content.right` — `screen.text` clips
  # at the screen, not the card — so the row ate the right border and the cue vanished.
  it "keeps the reset row inside the card on a narrow terminal" do
    v = PreferencesView.new
    v.open(:reset_all)
    backend = MemoryBackend.new(50, 30)
    v.render(Screen.new(backend), Rect.new(0, 0, 50, 30))
    backend.contains?("↵ reset").should be_true
    # …and the card's right border survives on every row it draws.
    box = v.overlay_box(Rect.new(0, 0, 50, 30))
    ((box.y + 1)...(box.bottom - 1)).each do |y|
      # side border, the strip's tee, or the scroll gauge: the row's two-row description
      # takes one row of a form that fitted exactly
      "│┤┃".includes?(backend.row(y)[box.right - 1]).should be_true
    end
  end

  # A description is the only place a setting says what it does, and the note was one row
  # of an 82-column card: `Command modifier` (274 columns) read as far as "^F ^B …".
  describe "the focused field's description" do
    area = Rect.new(2, 3, 76, 19) # the tab body of an 80x24 terminal
    hint = Gori::Hotkeys.retag(SettingsView::SECTIONS[:keys][0].hint)
    flat = ->(b : MemoryBackend, box : Rect) do
      ((box.y + 4)...(box.bottom - 2)).join(' ') { |y| b.row(y)[(box.x + 2)...(box.right - 2)].strip }
    end

    it "wraps onto the rows it needs and keeps the focused row in view" do
      v = PreferencesView.new
      v.open(:keys)
      backend = MemoryBackend.new(80, 24)
      v.render(Screen.new(backend), area)
      box = v.overlay_box(area)
      flat.call(backend, box).should contain(hint)
      backend.contains?("▎ Command modifier").should be_true
      backend.row(box.bottom - 2).should contain("esc close")
    end

    # On the strip the card used to say `←/→ pick a settings group, ↓ to edit` directly above
    # the key row that says `←/→ group · ↓/↵ enter`: one hint, twice, in one card.
    it "says the strip's keys once, on the key row" do
      v = PreferencesView.new
      v.open_default # on the strip
      backend = MemoryBackend.new(80, 24)
      v.render(Screen.new(backend), area)
      box = v.overlay_box(area)
      backend.row(box.bottom - 2).should contain("←/→ group · ↓/↵ enter")
      backend.contains?("pick a settings group").should be_false
      backend.row(box.bottom - 4).should contain("›") # a field row: the form keeps its last row
    end

    it "leaves the form three rows on a short card and ends a cut note with …" do
      short = Rect.new(2, 3, 76, 12)
      v = PreferencesView.new
      v.open(:keys)
      backend = MemoryBackend.new(80, 24)
      v.render(Screen.new(backend), short)
      box = v.overlay_box(short)
      box.h.should eq(10)
      backend.contains?("▎ Command modifier").should be_true
      backend.row(box.bottom - 3).should end_with("… │    ")           # one row of note, marked as cut
      backend.row(box.bottom - 4).should_not contain("which modifier") # still a form row
    end

    # Before the wrap these five rows were the form's, and a click on one moved focus to the
    # field drawn there (Editor keyset, Keyset playground).
    it "does not focus a field on a click inside the note" do
      v = PreferencesView.new
      v.open(:keys)
      backend = MemoryBackend.new(80, 24)
      v.render(Screen.new(backend), area)
      box = v.overlay_box(area)
      backend.row(box.bottom - 7).should contain("which modifier") # the note's first row
      ((box.bottom - 7)...(box.bottom - 2)).each do |y|
        v.click(area, box.x + 6, y)
        v.render(Screen.new(backend), area)
        backend.contains?("▎ Command modifier").should be_true
      end
    end

    # With room for it the card reserves the longest description's rows. Without that, a
    # long description took rows from the tallest group, which fitted exactly, and the form
    # scrolled and showed its gauge as focus moved.
    it "never scrolls the form on a terminal with room, whatever is focused" do
      tall = Rect.new(0, 0, 100, 70)
      backend = MemoryBackend.new(100, 70)
      SettingsView::SECTIONS.each_key do |sym|
        v = PreferencesView.new
        v.open(sym)
        box = v.overlay_box(tall)
        12.times do
          v.render(Screen.new(backend), tall)
          ((box.y + 1)...(box.bottom - 1)).each { |y| backend.row(y)[box.right - 1].should_not eq('┃'), sym.to_s }
          v.handle_key(pkey(DOWN))
        end
      end
    end
  end

  it "hides the factory-reset row where the host cannot live-apply it" do
    # The project picker has no shell to re-theme, rebuild a keymap or rebind the proxy, so
    # offering the verb there would half-work. It is gated with the openers it cannot host.
    picker = PreferencesView.new(Set{:theme})
    picker.open_default
    backend = MemoryBackend.new(120, 40)
    picker.render(Screen.new(backend), Rect.new(0, 0, 120, 40))
    backend.contains?("factory default").should be_false
  end

  # The picker has no :reset arm and no shell to confirm in, so a :reset outcome there would
  # be swallowed — the same silence on the Theme row that this change set removed elsewhere.
  it "blocks a reset where the host cannot perform one, out loud" do
    picker = PreferencesView.new(Set{:theme})
    picker.open(:theme)
    picker.handle_key(pctrl(Termisu::Input::Key::LowerR)).kind.should eq(:none)

    backend = MemoryBackend.new(120, 40)
    picker.render(Screen.new(backend), Rect.new(0, 0, 120, 40))
    backend.contains?("open a project to reset this").should be_true
  end

  it "keeps the global Settings title visible at the minimum width" do
    view = PreferencesView.new
    view.open(:general)
    backend = MemoryBackend.new(28, 18)
    view.render(Screen.new(backend), Rect.new(0, 0, 28, 18))
    backend.contains?("SETTINGS · global").should be_true
  end

  it "opens Prefix from Variables and shows that the change is global" do
    v = PreferencesView.new
    v.open(:env)
    v.handle_key(pkey(DOWN))
    backend = MemoryBackend.new(120, 40)
    v.render(Screen.new(backend), Rect.new(0, 0, 120, 40))
    backend.contains?("for all projects").should be_true
    out = v.handle_key(pkey(Termisu::Input::Key::Enter))
    out.kind.should eq(:open)
    out.section.should eq(:prefix)
    v.handle_key(pctrl(Termisu::Input::Key::LowerR)).kind.should eq(:none)
  end

  it "skips the empty Variables group before opening a project" do
    picker = PreferencesView.new(Set{:theme})
    picker.open_default
    3.times { picker.handle_key(pkey(RIGHT)) }
    picker.@group_labels.should eq(["General", "Appearance", "Editor & Keys", "Network", "AI"])
    picker.@group_labels[picker.@group].should eq("Network")
  end

  it "blocks opener rows the host has no editor for instead of emitting :open" do
    # The project picker passes Set{:theme}: Theme opens, everything else stays hidden and
    # Network's Host-overrides field is inert rather than opening a dead overlay.
    picker = PreferencesView.new(Set{:theme})
    picker.open(:network)
    # Network's last field is the "Host overrides" opener row.
    12.times { picker.handle_key(pkey(DOWN)) }
    picker.handle_key(pkey(Termisu::Input::Key::Enter)).kind.should_not eq(:open)
  end
end

# A paste is text, so it may only reach a text field. On the group strip, a toggle or a choice
# a printable key is a command (space flips a bool, a letter cycles a choice), so a clipboard
# pasted at the project picker's Settings screen or the in-app modal rewrote settings.
describe "PreferencesView#takes_pasted?" do
  it "refuses a paste on the strip and on a toggle, and takes one in a text field" do
    v = PreferencesView.new
    v.open_default
    space = pkey(Termisu::Input::Key::Space, ' ')
    letter = pkey(Termisu::Input::Key::LowerA, 'a')
    v.takes_pasted?(space).should be_false # the group strip
    into_fields(v)                         # General opens on a bool row
    v.takes_pasted?(space).should be_false
    v.takes_pasted?(letter).should be_false
    v.dirty?.should be_false

    found = false
    40.times do
      if v.takes_pasted?(letter)
        found = true
        v.handle_key(letter)
        v.dirty?.should be_true # a text field took the character
        break
      end
      v.handle_key(pkey(DOWN))
    end
    found.should be_true
    v.takes_pasted?(pkey(Termisu::Input::Key::Enter)).should be_false
  end

  it "answers for the in-app modal too" do
    ov = PreferencesOverlay.new
    ov.takes_pasted?(pkey(Termisu::Input::Key::Space, ' ')).should be_false
  end
end

private def type_setting(v : PreferencesView, text : String) : Nil
  text.each_char { |c| v.handle_key(pkey(Termisu::Input::Key.from_char(c), c)) }
end

describe Gori::Tui::PreferencesView, "search" do
  it "starts with the first typed character on the group strip and returns there on Escape" do
    v = PreferencesView.new
    v.open_default
    v.handle_key(pkey(RIGHT))
    area = Rect.new(0, 0, 80, 24)
    backend = MemoryBackend.new(area.w, area.h)
    v.render(Screen.new(backend), area, standalone: false)
    box = v.overlay_box(area)
    backend.row(box.y).should contain("/ Search")
    backend.row(box.y + 1).strip.should match(/^│ +│$/)

    type_setting(v, "BiNd port")
    v.@search.not_nil!.query.value.should eq("BiNd port")
    v.@search.not_nil!.selected.not_nil!.label.should eq("Bind Port")
    v.handle_key(pkey(ESC)).kind.should eq(:none)
    v.@on_strip.should be_true
    v.@group_labels[v.@group].should eq("Appearance")
    v.dirty?.should be_false
  end

  it "opens search from the compact button without changing the focused text field" do
    v = PreferencesView.new(Set{:theme})
    v.open(:editor)
    type_setting(v, "/tmp/editor")
    area = Rect.new(0, 0, 28, 12)
    box = v.overlay_box(area)
    backend = MemoryBackend.new(area.w, area.h)
    v.render(Screen.new(backend), area)
    row = backend.row(box.y + 1)
    row.should contain("Search")
    row.should contain("Ctrl+F")
    row[box.right - 1].should eq('│')
    v.click(area, row.index!("Search"), box.y + 1).kind.should eq(:none)
    type_setting(v, "gutter")
    v.handle_key(pkey(Termisu::Input::Key::Enter)).kind.should eq(:none)
    v.@forms[:display].@focused.should eq(SettingsView::DISPLAY_GUTTER)
    v.@forms[:editor].@values.first.should end_with("/tmp/editor")
    v.dirty?.should be_true
  end

  it "keeps Review and Search separate and lets the Back button restore the form" do
    v = PreferencesView.new
    v.open(:general)
    v.handle_key(pkey(RIGHT))
    area = Rect.new(0, 0, 84, 20)
    backend = MemoryBackend.new(area.w, area.h)
    screen = Screen.new(backend)
    y = v.overlay_box(area).y
    v.render(screen, area)
    header = backend.row(y)
    header.should contain("Ctrl+S Review")
    header.should contain("/ Search")
    v.click(area, header.index!("Search"), y)
    v.render(screen, area)
    backend.row(y).should contain("Esc Back")
    v.click(area, backend.row(y).index!("Back"), y)
    v.@search.should be_nil
    v.dirty?.should be_true
    v.@on_strip.should be_false
  end

  it "shows one result per row, highlights the query and previews the selection" do
    v = PreferencesView.new
    v.open_default
    type_setting(v, "TiMeOut")
    area = Rect.new(0, 0, 84, 14)
    box = v.overlay_box(area)
    backend = MemoryBackend.new(area.w, area.h)
    screen = Screen.new(backend)
    v.handle_key(pkey(DOWN))
    v.render(screen, area, standalone: false)
    backend.row(box.y + 2).should contain("2 / 3")
    backend.row(box.y + 4).should contain("General › Statusline")
    y = box.y + 5
    row = backend.row(y)
    row.should contain("Connect timeout (s)")
    row.should contain("Network")
    row.should_not contain("Network › Network")
    backend.fg_at(row.index!("timeout"), y).should eq(Theme.focus_gold)
    backend.fg_at(row.index!("Connect"), y).should eq(Theme.text_bright)
    backend.row(box.bottom - 3).should contain("TCP/proxy connect")
    backend.row(box.bottom - 2).should contain("Go to setting")
    v.wheel(1)
    v.render(screen, area, standalone: false)
    backend.row(box.bottom - 3).should contain("initial read/write")
    v.click(area, box.x + 5, box.bottom - 3)
    v.@search.should_not be_nil
    v.click(area, box.x + 5, y)
    v.@search.should be_nil
    v.@forms[:network].@focused.should eq(SettingsView::NETWORK_CONNECT_TIMEOUT)
  end

  it "focuses an exact field across groups and keeps edits when jumping and cancelling" do
    v = PreferencesView.new
    v.open(:editor)
    type_setting(v, "/tmp/editor")
    editor = v.@forms[:editor]
    editor.@values.first.should end_with("/tmp/editor")
    v.handle_key(pctrl(Termisu::Input::Key::LowerF))
    type_setting(v, "absentxxx")
    v.handle_key(pkey(Termisu::Input::Key::Enter)).kind.should eq(:none)
    v.handle_key(pkey(ESC)).kind.should eq(:none)
    v.@group_labels[v.@group].should eq("Editor & Keys")
    v.handle_key(pctrl(Termisu::Input::Key::LowerF))
    type_setting(v, "ViM")
    v.handle_key(pkey(Termisu::Input::Key::Enter)).kind.should eq(:none)
    v.@forms[:keys].@focused.should eq(1)
    v.dirty?.should be_true
    editor.@values.first.should end_with("/tmp/editor")
    v.handle_key(pkey(ESC)).kind.should eq(:none)
  end

  it "skips headers and prefers the named field to a broad section alias" do
    v = PreferencesView.new
    v.open_default
    type_setting(v, "/layout")
    v.handle_key(pkey(Termisu::Input::Key::Enter))
    v.@forms[:display].@focused.should eq(1)
    type_setting(v, "/picker wallpaper")
    v.handle_key(pkey(Termisu::Input::Key::Enter))
    idx = v.@forms[:display].@focused
    SettingsView::SECTIONS[:display][idx].label.should eq("Picker wallpaper")
  end

  it "navigates section matches and focuses openers without running them" do
    v = PreferencesView.new
    v.open_default
    type_setting(v, "/notifications")
    v.handle_key(pkey(DOWN))
    v.handle_key(pkey(Termisu::Input::Key::Enter))
    v.@forms[:notifications].@focused.should eq(1)
    type_setting(v, "/hotkeys")
    v.handle_key(pkey(Termisu::Input::Key::Enter)).kind.should eq(:none)
    v.handle_key(pkey(Termisu::Input::Key::Enter)).section.should eq(:hotkeys)
  end

  it "uses the picker's available rows and shows an empty result on a narrow card" do
    v = PreferencesView.new(Set{:theme})
    area = Rect.new(0, 0, 32, 12)
    v.open_default
    ["prefix", "hotkeys", "host overrides", "keyset playground"].each do |query|
      type_setting(v, "/#{query}")
      backend = MemoryBackend.new(32, 12)
      v.render(Screen.new(backend), area)
      backend.contains?("No matching settings").should be_true
      backend.contains?("Esc   Back to Settings").should be_true
      v.nav_hint.should eq("esc back")
      v.handle_key(pkey(ESC)).kind.should eq(:none)
    end
    type_setting(v, "/dark mode")
    box = v.overlay_box(area)
    backend = MemoryBackend.new(32, 12)
    v.render(Screen.new(backend), area)
    backend.row(box.y + 4).should contain("Theme")
    backend.row(box.y + 4).should contain("Appearance")
    v.click(area, box.x + 3, box.y + 4).kind.should eq(:none)
    v.handle_key(pkey(Termisu::Input::Key::Enter)).section.should eq(:theme)
  end
end

private def review_settings(v : PreferencesView)
  v.handle_key(pctrl(Termisu::Input::Key::LowerS))
end

describe PreferencesView, "pending changes" do
  it "reviews only changed fields and returns to the exact field without saving" do
    v = PreferencesView.new
    v.open(:general)
    v.handle_key(pkey(DOWN))
    v.handle_key(pkey(RIGHT))
    v.handle_key(pctrl(Termisu::Input::Key::LowerF))
    type_setting(v, "drag release")
    v.handle_key(pkey(Termisu::Input::Key::Enter))
    v.handle_key(pkey(RIGHT))

    review_settings(v).kind.should eq(:none)
    b = MemoryBackend.new(80, 22)
    v.render(Screen.new(b), Rect.new(0, 0, 80, 22))
    b.contains?("PENDING CHANGES").should be_true
    b.contains?("Confirm before quit").should be_true
    b.contains?("Drag release").should be_true
    b.contains?("System clipboard").should be_false
    b.contains?(" → ").should be_true
    v.handle_key(pkey(Termisu::Input::Key::Enter))
    v.@forms[:general].@focused.should eq(1)
    v.handle_key(pkey(RIGHT))
    review_settings(v)
    v.@search.not_nil!.matches.size.should eq(1)
    v.handle_key(pkey(ESC)).kind.should eq(:none)
    v.dirty?.should be_true
    v.handle_key(pkey(ESC)).kind.should eq(:none)
  end

  it "validates every section before applying any, then focuses the invalid field" do
    v = PreferencesView.new
    v.open(:general)
    before = Gori::Settings.clipboard_osc52?
    v.handle_key(pkey(RIGHT))
    v.@forms[:notifications].@values[2] = "0"
    review_settings(v)
    review_settings(v).kind.should eq(:none)
    Gori::Settings.clipboard_osc52?.should eq(before)
    v.@forms[:notifications].@focused.should eq(2)
    v.@status.to_s.should contain("invalid notification retention")
    v.@forms[:general].dirty?.should be_true
    v.@forms[:notifications].dirty?.should be_true
  end

  it "does not repeat a command in the review and supports a compact mouse jump" do
    v = PreferencesView.new(Set{:theme})
    v.open_default
    v.@forms[:statusline].@values[1] = "private-command"
    review_settings(v)
    area = Rect.new(0, 0, 32, 12)
    box = v.overlay_box(area)
    b = MemoryBackend.new(area.w, area.h)
    v.render(Screen.new(b), area)
    b.contains?("Ctrl+S Save all").should be_true
    b.contains?("private-command").should be_false
    v.click(area, box.x + 4, box.y + 5)
    v.@search.should be_nil
    v.@forms[:statusline].@focused.should eq(1)
    v.dirty?.should be_true
  end

  it "keeps a refused batch dirty and reports the live changes to its host" do
    dir = File.tempname("gori-review-refused")
    Dir.mkdir_p(dir)
    home = ENV["GORI_HOME"]?
    before = {Gori::Settings.confirm_quit?, Gori::Settings.notify_bell?}
    begin
      ENV["GORI_HOME"] = dir
      Gori::Settings.warning_io = nil
      Gori::Settings.reset_load_warning_guard
      File.write(Gori::Settings.path, "[]")
      Gori::Settings.load
      v = PreferencesView.new
      v.open_default
      v.@forms[:general].@values[1] = Gori::Settings.confirm_quit? ? "off" : "on"
      v.@forms[:notifications].@values[0] = Gori::Settings.notify_bell? ? "off" : "on"
      review_settings(v)
      result = review_settings(v)
      result.sections.should eq([:general, :notifications])
      result.message.to_s.should contain("could not save")
      File.read(Gori::Settings.path).should eq("[]")
      v.dirty?.should be_true
      review_settings(v)
      v.@search.not_nil!.matches.size.should eq(2)
    ensure
      File.write(Gori::Settings.path, "{}")
      Gori::Settings.load
      Gori::Settings.confirm_quit = before[0]
      Gori::Settings.notify_bell = before[1]
      home ? (ENV["GORI_HOME"] = home) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
    end
  end

  it "applies each changed section once and clears the review after a successful write" do
    dir = File.tempname("gori-review-settings")
    Dir.mkdir_p(dir)
    home = ENV["GORI_HOME"]?
    initial = {Gori::Settings.confirm_quit?, Gori::Settings.notify_bell?}
    begin
      ENV["GORI_HOME"] = dir
      ov = PreferencesOverlay.new(:general)
      applied = [] of Symbol
      ov.on_saved = ->(sym : Symbol, _msg : String) { applied << sym; nil }
      ov.view.@forms[:general].@values[1] = initial[0] ? "off" : "on"
      ov.view.@forms[:notifications].@values[0] = initial[1] ? "off" : "on"
      key = pctrl(Termisu::Input::Key::LowerS)
      ov.handle_key(key)
      applied.should be_empty
      ov.handle_key(key)
      applied.should eq([:general, :notifications])
      ov.view.dirty?.should be_false
      File.file?(Gori::Settings.path).should be_true
      Gori::Settings.confirm_quit?.should eq(!initial[0])
      Gori::Settings.notify_bell?.should eq(!initial[1])
      ov.handle_key(key)
      ov.view.@status.should eq("No pending changes")
      applied.size.should eq(2)
    ensure
      Gori::Settings.confirm_quit = initial[0]
      Gori::Settings.notify_bell = initial[1]
      home ? (ENV["GORI_HOME"] = home) : ENV.delete("GORI_HOME")
      FileUtils.rm_rf(dir)
    end
  end
end

private def focus_wallpaper(view)
  type_setting(view, "/picker wallpaper")
  view.handle_key(pkey(Termisu::Input::Key::Enter))
  view.@forms[:display].wallpaper_field?.should be_true
end

describe PreferencesView, "picker wallpapers" do
  it "keeps a selected scene pending until Display is saved" do
    with_wallpapers do
      v = PreferencesView.new
      v.open_default
      focus_wallpaper(v)
      type_setting(v, " ")
      v.wheel(Gori::Settings::PICKER_WALLPAPERS.index!("hanriver"))
      enter = pkey(Termisu::Input::Key::Enter)
      v.handle_key(enter)
      v.@forms[:display].wallpaper_value.should eq("hanriver")
      Gori::Settings.picker_wallpaper.should eq("stars")
      v.handle_key(enter).section.should eq(:display)
      Gori::Settings.picker_wallpaper.should eq("hanriver")
      JSON.parse(File.read(Gori::Settings.path))["display"]["picker_wallpaper"].should eq("hanriver")
    end
  end

  it "keeps the file suffix and position visible while cycling long names" do
    with_wallpapers do |dir|
      stem = "guide-for-our-application-wallpaper-"
      1.upto(10) { |i| File.write(File.join(dir, "#{stem}#{i.to_s.rjust(2, '0')}.txt"), "art") }
      v = PreferencesView.new
      v.open_default
      focus_wallpaper(v)
      builtins = Gori::Settings::PICKER_WALLPAPERS.size
      (builtins - 1).times { v.handle_key(pkey(RIGHT)) }
      %w[01 02].each_with_index do |suffix, i|
        v.handle_key(pkey(RIGHT))
        [40, 64, 100].each do |width|
          grid = MemoryBackend.new(width, 20)
          v.render(Screen.new(grid), Rect.new(0, 0, width, 20))
          row = grid.grid.map(&.join).find!(&.includes?("Picker wallpaper"))
          row.should contain("#{builtins + i + 1}/#{builtins + 10}")
          row.should contain(width >= 64 ? "#{suffix}.txt" : suffix)
          row.should contain("guide") if width >= 64
        end
      end
    end
  end

  it "cycles through built-ins and sorted files, saves once and resets without deleting files" do
    with_wallpapers do |dir|
      %w[gold bird].each { |name| File.write(File.join(dir, "#{name}.txt"), name) }
      v = PreferencesView.new(Set{:theme})
      v.open_default
      focus_wallpaper(v)
      %w[gold orbit hanriver neon plum contours aurora custom:bird custom:gold stars].each do |value|
        v.handle_key(pkey(RIGHT))
        v.@forms[:display].wallpaper_value.should eq(value)
      end
      v.handle_key(pkey(Termisu::Input::Key::Left))
      Gori::Settings.picker_wallpaper.should eq("stars")
      enter = pkey(Termisu::Input::Key::Enter)
      v.handle_key(enter).section.should eq(:display)
      JSON.parse(File.read(Gori::Settings.path))["display"]["picker_wallpaper"].should eq("custom:gold")
      v.handle_key(pctrl(Termisu::Input::Key::LowerR))
      v.handle_key(enter).section.should eq(:display)
      Gori::Settings.picker_wallpaper.should eq("stars")
      File.read(File.join(dir, "gold.txt")).should eq("gold")
    end
  end

  it "previews, cancels and reopens with new drawings in either settings host" do
    with_wallpapers do |dir|
      v = PreferencesView.new
      v.open_default
      focus_wallpaper(v)
      path = File.join(dir, "cat.txt")
      File.write(path, "=^.^=")
      type_setting(v, " ")
      v.takes_pasted?(pkey(Termisu::Input::Key::Space, ' ')).should be_false
      v.set_preedit("text").should be_false
      v.wheel(Gori::Settings::PICKER_WALLPAPERS.size)
      area = Rect.new(0, 0, 80, 24)
      grid = MemoryBackend.new(80, 24)
      v.render(Screen.new(grid), area)
      grid.contains?("=^.^=").should be_true
      grid.contains?("5×1 · Left").should be_true
      v.handle_key(pkey(ESC)).kind.should eq(:none)
      v.dirty?.should be_false
      File.write(path, "\e[0m")
      type_setting(v, " ")
      Gori::Settings::PICKER_WALLPAPERS.size.times { v.handle_key(pkey(DOWN)) }
      v.render(Screen.new(grid), area)
      grid.contains?("Use printable ASCII only").should be_true
      v.handle_key(pkey(Termisu::Input::Key::Enter))
      v.@wallpapers.should_not be_nil
      v.handle_key(pkey(ESC))
      File.write(path, "new cat")
      type_setting(v, " ")
      v.wheel(Gori::Settings::PICKER_WALLPAPERS.size)
      v.render(Screen.new(grid), area, standalone: false)
      grid.contains?("new cat").should be_true
      v.handle_key(pkey(Termisu::Input::Key::Enter))
      v.@forms[:display].wallpaper_value.should eq("custom:cat")
      Gori::Settings.picker_wallpaper.should eq("stars")
      File.exists?(Gori::Settings.path).should be_false
    end
  end

  it "rechecks an edited file on batch save and keeps all working copies on rejection" do
    original = Gori::Settings.confirm_quit?
    with_wallpapers do |dir|
      file = File.join(dir, "cat.txt")
      File.write(file, "cat")
      v = PreferencesView.new
      v.open_default
      v.@forms[:general].@values[1] = original ? "off" : "on"
      focus_wallpaper(v)
      type_setting(v, " ")
      v.wheel(Gori::Settings::PICKER_WALLPAPERS.size)
      v.handle_key(pkey(Termisu::Input::Key::Enter))
      File.write(file, "bad\tcat")
      review_settings(v)
      v.@search.not_nil!.matches.size.should eq(2)
      review_settings(v).kind.should eq(:none)
      v.@status.to_s.should contain("Replace tabs")
      v.@forms[:display].wallpaper_field?.should be_true
      Gori::Settings.confirm_quit?.should eq(original)
      Gori::Settings.picker_wallpaper.should eq("stars")
      File.exists?(Gori::Settings.path).should be_false
      File.write(file, "cat")
      review_settings(v)
      review_settings(v).sections.should eq([:general, :display])
      Gori::Settings.confirm_quit?.should eq(!original)
      Gori::Settings.picker_wallpaper.should eq("custom:cat")
      v.dirty?.should be_false
    end
  ensure
    Gori::Settings.confirm_quit = original unless original.nil?
  end

  it "keeps a missing profile choice editable without blocking other display changes" do
    original = Gori::Settings.show_gutter
    with_wallpapers do
      Gori::Settings.picker_wallpaper = "custom:gone"
      v = PreferencesView.new
      v.open_default
      focus_wallpaper(v)
      type_setting(v, " ")
      v.@wallpapers.not_nil!.choice.should be_nil
      v.handle_key(pkey(ESC))
      type_setting(v, "/gutter")
      v.handle_key(pkey(Termisu::Input::Key::Enter))
      v.handle_key(pkey(RIGHT))
      v.handle_key(pkey(Termisu::Input::Key::Enter)).section.should eq(:display)
      Gori::Settings.show_gutter.should eq(!original)
      Gori::Settings.picker_wallpaper.should eq("custom:gone")
    end
  ensure
    Gori::Settings.show_gutter = original unless original.nil?
  end
end

describe PreferencesView, "wallpaper preview dimensions" do
  it "uses a wider preview for landscapes when there is room and restores the original form" do
    with_wallpapers do |dir|
      File.write(File.join(dir, "wide.txt"), ("^" * 109 + "\n") * 8)
      v = PreferencesView.new
      v.open_default
      focus_wallpaper(v)
      area = Rect.new(0, 0, 160, 48)
      before = v.overlay_box(area)
      type_setting(v, " ")
      v.wheel(Gori::Settings::PICKER_WALLPAPERS.size)
      grid = MemoryBackend.new(area.w, area.h)
      v.render(Screen.new(grid), area)
      grid.contains?("^" * 109).should be_true
      grid.contains?("cropped").should be_false
      v.click(area, 0, 0).kind.should eq(:none)
      v.overlay_box(area).should eq(before)
      v.dirty?.should be_false
    end
  end
end

describe PreferencesView do
  it "rechecks allowed editors after the picker has already searched the catalog" do
    allowed = Set{:theme, :hotkeys}
    v = PreferencesView.new(allowed)
    v.open_default
    type_setting(v, "/hotkeys")
    v.@search.try(&.matches.any? { |hit| hit.label == "Key Bindings" }).should be_true
    v.handle_key(pkey(ESC))
    allowed.delete(:hotkeys)
    v.open_default
    type_setting(v, "/hotkeys")
    v.@search.try(&.matches.any? { |hit| hit.label == "Key Bindings" }).should be_false
  end
end
