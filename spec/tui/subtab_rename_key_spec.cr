require "../support/settings"
require "../support/verb_registry"
require "../../src/gori/tui/navigation_hints"
require "../support/memory_backend"

# The sub-tab strip renames on the space menu's Rename letter (#1295). It was `r`, while the
# menu's Rename is `e` on all nine strips and its `r` is Send/Run on four of them, so the same
# card taught two spellings for one action and put the strip's key on another row's letter.
#
# The letter `rename_chord?` claims must be the lexicon's `:rename`, and the strip
# hint and Help rows must name that letter. Comments are stripped first — a comment explaining
# the rule contains the tokens the rule looks for.
private def code_lines(path : String) : Array(String)
  File.read(path).lines.reject(&.lstrip.starts_with?('#'))
end

private def tui_src(*parts : String) : String
  File.join(__DIR__, "..", "..", "src", "gori", "tui", *parts)
end

describe "the strip's rename key" do
  runner = code_lines(tui_src("runner.cr"))
  start = runner.index(&.includes?("def rename_chord?"))
  guard = start ? runner[start + 1] : ""
  letter = guard.match(/lower_([a-z])\?/).try(&.[1])
  rename = Gori::Verb::Lexicon.letter(:rename).to_s

  it "is the space menu's Rename letter" do
    letter.should eq(rename)
  end

  it "is named by the strip hint" do
    runner.any?(&.includes?("rename: renameable_subtabs?")).should be_true
    [true, false].each do |enabled|
      row = Gori::Tui::NavigationHints.strip(Gori::Verbs.registry,
        fixed: false, create: true, close: true, find: true, mark: true, rename: enabled, marked: 0)
      backend = MemoryBackend.new(180, 1)
      row.draw(Gori::Tui::Screen.new(backend), 0, 0, 180)
      backend.row(0).includes?("#{rename}:Rename").should eq(enabled)
    end
  end

  # A Help row names the key column first and pairs it with the description by ` · ` position
  # ("^W · e" ↔ "close · rename…"), so the rename clause's key is the key column's last token.
  it "is named by every Help row that documents it" do
    rows = code_lines(tui_src("help_view.cr")).compact_map do |line|
      next unless m = line.match(/Item\.new\("([^"]*)", "([^"]*rename[^"]*)"/)
      next if m[2].includes?("right-click")
      {m[1], m[2]}
    end
    rows.size.should be >= 4
    rows.each { |(keys, what)| keys.split(" · ").last.should eq(rename), "#{keys} — #{what}" }
  end
end
