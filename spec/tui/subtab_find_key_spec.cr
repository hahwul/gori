require "../support/settings"
require "../support/verb_registry"
require "../../src/gori/tui/navigation_hints"
require "../support/memory_backend"

# `f` on the sub-tab strip opens the ⌕ picker from whichever chip the operator is standing on.
#
# The Runner integration spec exercises a real strip. These source checks also cover
# the width-independent condition and the letter used by every strip.
#
#   1. The gate is EXISTENCE (`subtab_find_shown?`), not WIDTH (`subtab_find_icon_rect`).
#      A terminal too narrow to draw the pill is precisely where the `←` route already fails —
#      `step_left_or_find` checks the rect and no-ops — so a key that vanished with the glyph
#      would leave the one state with no keyboard route to the picker at all.
#   2. The strip hint names the same letter the handler claims. The hint is a hand-written
#      string with no compiler behind it, and it is the operator's only notice that the key
#      exists (strip focus returns before the keymap, so the key is in no menu and no Hotkeys
#      row). The letter is READ from the handler here rather than spelled twice, so changing
#      one side fails rather than drifting.
#
# Comments are stripped before every check: a comment explaining a rule contains the tokens the
# rule looks for, and a whole-file `includes?` passes on the strength of its own prose. This
# file has been fooled that way three times.
private def code_lines(path : String) : Array(String)
  File.read(path).lines.reject(&.lstrip.starts_with?('#'))
end

private def tui_src(*parts : String) : String
  File.join(__DIR__, "..", "..", "src", "gori", "tui", *parts)
end

# The body of a `private def name` at method indentation, comments already gone.
private def method_body(lines : Array(String), name : String) : Array(String)
  start = lines.index(&.includes?("def #{name}"))
  start.should_not be_nil, "#{name} is gone — this scan rotted before the rule did"
  indent = lines[start.not_nil!][/^\s*/]
  rest = lines[start.not_nil! + 1..]
  stop = rest.index! { |l| l.rstrip == "#{indent}end" }
  rest[0...stop]
end

describe "the strip's find-sub-tab key" do
  subtabs = code_lines(tui_src("runner", "subtabs.cr"))
  guard = method_body(subtabs, "find_subtab_chord?").join('\n')
  letter = guard.match(/lower_([a-z])\?/).try(&.[1])

  it "claims a bare letter and hands it to the shared picker entrance" do
    letter.should_not be_nil, "find_subtab_chord? no longer matches a letter key"
    # The arm, and the one method behind every entrance to the picker (pill ↵, click, verbs).
    arm = subtabs.index(&.includes?("find_subtab_chord?(ev)"))
    arm.should_not be_nil
    subtabs[arm.not_nil! + 1].should contain("subtab_search_open")
  end

  it "gates on whether the strip HAS a picker, never on whether the pill fits" do
    guard.should contain("subtab_find_shown?")
    # `subtab_find_icon_rect` recomputes the layout to answer "is the pill on screen at this
    # width", and `subtab_find_focused?` is that plus a focus hint. Either one as the gate
    # re-closes the narrow-terminal hole this key was added to open.
    guard.should_not contain("subtab_find_icon_rect")
    guard.should_not contain("subtab_find_focused?")
  end

  it "renders the handler's find letter only when the strip supports it" do
    runner = code_lines(tui_src("runner.cr"))
    strip = method_body(runner, "strip_hints").join('\n')
    strip.should contain("controller = @tabs[@active_tab]?")
    strip.should contain("find: controller.try(&.subtab_find_shown?)")
    registry = Gori::Verbs.registry
    {true, false}.each do |create|
      {true, false}.each do |enabled|
        row = Gori::Tui::NavigationHints.strip(registry, fixed: false, create: create, close: true,
          find: enabled, mark: true, rename: true, marked: 0)
        backend = MemoryBackend.new(180, 1)
        row.draw(Gori::Tui::Screen.new(backend), 0, 0, 180)
        line = backend.row(0)
        line.includes?("#{letter}:Find").should eq(enabled)
      end
    end
  end

  it "does not advertise Find on a fixed strip" do
    row = Gori::Tui::NavigationHints.strip(Gori::Verbs.registry,
      fixed: true, create: false, close: false, find: false, mark: false, rename: false, marked: 0)
    backend = MemoryBackend.new(180, 1)
    row.draw(Gori::Tui::Screen.new(backend), 0, 0, 180)
    backend.row(0).should_not contain(":Find")
  end
end
