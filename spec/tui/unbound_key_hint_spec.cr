require "../spec_helper"
require "../support/memory_backend"

include Gori::Tui

# A bare printable that nothing in the current scope (or Global) binds used to vanish — and
# the letters that WERE Global breath keys fired instead (`s` flipped the scope lens, `c`
# stopped capture) with nothing on screen tying the flip to the typing. `Runner.new` owns a
# terminal, so the rule is pinned through the pure class method the key tail defers to.
describe "Runner.unbound_key_hint" do
  registry = Gori::Verbs.registry
  it "names a bare letter and the two ways out" do
    hint = Runner.unbound_key_hint(Gori::Verb::Chord.new("x"), registry).not_nil!.plain
    hint.should contain("‹x›")
    hint.should contain("Space:Menu")
    hint.should contain("?:Help")
  end

  it "spells a typed capital as the shifted chord it arrived as" do
    Runner.unbound_key_hint(Gori::Verb::Chord.new("x", shift: true), registry).not_nil!.plain.should contain("‹Shift+X›")
  end

  it "stays silent for a modified chord — those are deliberate" do
    Runner.unbound_key_hint(Gori::Verb::Chord.new("x", ctrl: true), registry).should be_nil
    Runner.unbound_key_hint(Gori::Verb::Chord.new("x", alt: true), registry).should be_nil
  end

  it "stays silent for every named key — navigation is legitimately unbound in some scopes" do
    Gori::Verb::Chord::NAMED_KEYS.each do |name|
      Runner.unbound_key_hint(Gori::Verb::Chord.new(name), registry).should be_nil
      Runner.unbound_key_hint(Gori::Verb::Chord.new(name, shift: true), registry).should be_nil
    end
  end

  it "resolves the help token against the live keymap" do
    line = Runner.unbound_key_hint(Gori::Verb::Chord.new("x"), registry).not_nil!.plain
    line.should contain("?:Help")
    line.should_not contain("{help.hotkeys}")
  end

  it "tells a text editor in READ how to type, from the live keymap" do
    # A first-timer in the Repeater's READ request typed `xd` and lost the request line; the
    # unbound letters in between said "nothing bound here", which reads as "typing is broken".
    line = Runner.unbound_key_hint(Gori::Verb::Chord.new("e"), registry, read_mode: true).not_nil!.plain
    line.should eq("‹e› — READ mode  Enter/i:Type  Space:Menu")
  end
end

# A Global breath letter that fires from an editor in READ keeps its meaning (#1375), but its
# toast says where it came from: `c` stopping capture mid-"typing" otherwise reads as the
# proxy breaking on its own.
describe "Runner.read_mode_global?" do
  registry = Gori::Verbs.registry
  capture = registry["capture.toggle"]
  lens = registry["scope.toggle-lens"]

  it "tags a bare Global letter from a READ editor" do
    Runner.read_mode_global?(capture, Gori::Verb::Chord.new("c"), true).should be_true
    Runner.read_mode_global?(lens, Gori::Verb::Chord.new("s"), true).should be_true
  end

  it "leaves every other press alone" do
    Runner.read_mode_global?(capture, Gori::Verb::Chord.new("c"), false).should be_false
    Runner.read_mode_global?(registry["editor.insert"], Gori::Verb::Chord.new("i"), true).should be_false
    Runner.read_mode_global?(registry["nav.pos1"], Gori::Verb::Chord.new("1"), true).should be_false
    Runner.read_mode_global?(capture, Gori::Verb::Chord.new("c", ctrl: true), true).should be_false
  end

  it "appends the way to type, resolved against the live keymap" do
    Gori::Hotkeys.expand(registry, Runner.read_mode_note(Runner::CAPTURE_OFF_TOAST))
      .should eq("proxy stopped · READ: i/↵ to type")
  end

  # The on toast is the off toast's pair: both say what happened to the listener.
  it "pairs the capture toasts and keeps the on one inside 80×24's 59 columns" do
    Runner::CAPTURE_ON_TOAST.should eq("proxy listening")
    Gori::Hotkeys.expand(registry, Runner.read_mode_note(Runner::CAPTURE_ON_TOAST)).size.should be <= 59
  end
end

# `c` and `i` are bare letters live on the tab bar a session lands on: one closes the listener,
# the other holds every request, and neither shows on the tab being looked at. When a KEY
# tripped one, its toast names that key as the way back.
describe "Runner.undo_key_note" do
  it "keeps the key on the toast's own segment, where a narrow status row cannot drop it" do
    note = Runner.undo_key_note("intercept ON — held traffic waits", "i", "turns it off")
    note.should eq("intercept ON — held traffic waits (i turns it off)")
    note.should_not contain(" · ")
    # 80×24 leaves the tab bar 59 hint columns beside the companion chip.
    note.size.should be <= 59
    read = Runner.read_mode_note(Runner.undo_key_note(Runner::CAPTURE_OFF_TOAST, "c", "turns it back on"))
    Gori::Hotkeys.expand(Gori::Verbs.registry, read).size.should be <= 59
  end

  # It stood over the row naming forward and drop once the first message was held.
  it "is over once a message waits on the Intercept tab, and no other toast is" do
    on = Runner.undo_key_note(InterceptController::ON_NOTICE, "i", "turns it off")
    Runner.intercept_notice_over?(on, :intercept, 1).should be_true
    Runner.intercept_notice_over?(on, :intercept, 0).should be_false
    Runner.intercept_notice_over?(on, :history, 1).should be_false
    Runner.intercept_notice_over?("copied 12b to clipboard", :intercept, 1).should be_false
    Runner.intercept_notice_over?(nil, :intercept, 1).should be_false
  end

  it "keeps navigation, palette and help at 59 cells before adding Projects" do
    row = NavigationHints.tabs(Gori::Verbs.registry, more: false)
    backend = MemoryBackend.new(59, 1)
    row.draw(Screen.new(backend), 0, 0, 59)
    line = backend.row(0)
    {":Tabs", ":Open", ":Palette", ":Help"}.each { |label| line.should contain(label) }
    line.should_not contain(":Projects")
  end

  # The add-rule toast's lens clause is the part a narrow status row drops whole, so it has to
  # fit beside any rule count.
  it "keeps the add-rule toast's lens clause inside 59 columns" do
    tail = " · {space:scope.lens-toggle} filters to scope"
    File.read("src/gori/tui/controllers/project_controller.cr").should contain(tail)
    toast = Gori::Hotkeys.expand_menu_paths(Gori::Verbs.registry, "scope rule added — 1000 rules#{tail}")
    toast.size.should be <= 59
  end
end

# The tab-bar `/` on a tab with no filter below used to read "nothing bound here", and the
# rest of the typed word ran Global keys (`s` lens, `c` stops capture).
describe "Runner.no_filter_hint" do
  it "names the tab, says it has no filter and points at the palette, inside 59 columns" do
    registry = Gori::Verbs.registry
    Runner.no_filter_hint("Project", registry).plain
      .should eq("‹/› — Project has no filter here  Ctrl+P:Search actions")
    Gori::Tui::Chrome::TABS.each do |(sym, _)|
      line = Runner.no_filter_hint(Runner.filing_origin_label(sym), registry)
      line.fit(59).width.should be <= 59
    end
  end
end

# Function keys are no chord, so F1…F24 used to vanish without a word.
describe "Runner.function_key_hint" do
  it "says gori binds no function keys and names help and the palette, inside 59 columns" do
    registry = Gori::Verbs.registry
    Runner.function_key_hint(Termisu::Input::Key::F5.to_s, registry).plain
      .should eq("‹F5› — gori binds no function keys  ?:Help  Ctrl+P:Palette")
    Runner.function_key_hint("F24", registry).fit(59).width.should be <= 59
  end
end

# A key the tab claims while its verb cannot run is held, not handed to Global
# (`Verb::Keymap#held_from_global`, DESIGN.md §7 2026-11-25), and says so in the palette's words.
describe "Runner.not_available_toast" do
  it "names the held verb in the palette's refusal wording" do
    Runner.not_available_toast("Compare snapshots").should eq("Compare snapshots: not available here")
    Runner.not_available_toast("Compare snapshots", any_more: true).should eq("Compare snapshots: not available here any more")
  end

  # Issues NOTES in READ, no RELATED row, `s`: before the hold this was the scope lens with
  # #1375's READ note; the held refusal keeps the note.
  it "tags a held bare letter from an editor in READ, as a fired Global letter is" do
    s = Gori::Verb::Chord.new("s")
    Runner.held_key_toast("Go to source", s, read_mode: true)
      .should eq(Runner.read_mode_note("Go to source: not available"))
    Runner.held_key_toast("Go to source", s, read_mode: false).should eq("Go to source: not available here")
    Runner.held_key_toast("Go to source", Gori::Verb::Chord.new("s", ctrl: true), read_mode: true)
      .should eq("Go to source: not available here")
  end

  it "fits the 59-column status row for every tab verb that holds a Global letter" do
    reg = Gori::Verbs.registry
    km = Gori::Verb::Keymap.build(reg)
    reg.each do |v|
      next if v.scope.global? || v.scope.editor?
      v.chords.each do |chord|
        next unless km.lookup_in(chord, v.scope) == v.id && km.lookup_in(chord, Gori::Verb::Scope::Global)
        Runner.not_available_toast(v.title).size.should be <= 59, v.id
        read = Gori::Hotkeys.expand(reg, Runner.held_key_toast(v.title, chord, read_mode: true))
        read.size.should be <= 59, "#{v.id} from READ: #{read}"
      end
    end
  end
end
