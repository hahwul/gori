require "../support/settings"
require "../../src/gori/tui/preferences_search"
require "../support/memory_backend"

include Gori::Tui

describe PreferencesSearch do
  it "ranks field names before descriptions and avoids duplicate section aliases" do
    hits = [
      PreferencesSearch::Hit.new(0, 0, "Order", "Display", "display order", "preview"),
      PreferencesSearch::Hit.new(0, 1, "Limit", "Display", "display limit", description: "preview size"),
      PreferencesSearch::Hit.new(0, 2, "Preview", "Display", "display preview"),
    ]
    search = PreferencesSearch.new(hits)
    "display PREVIEW".each_char do |char|
      search.edit(Termisu::Event::Key.new(Termisu::Input::Key.from_char(char), char: char))
    end
    search.matches.map(&.label).should eq(["Preview", "Limit"])
  end

  it "keeps the mouse aligned with scrolled results and excludes the preview" do
    hits = Array.new(6) { |i| PreferencesSearch::Hit.new(0, i, "Item #{i}", "Group") }
    search = PreferencesSearch.new(hits)
    box = Rect.new(2, 1, 24, 10)
    backend = MemoryBackend.new(28, 12)
    search.move(4)
    search.render(Screen.new(backend), box, standalone: false)
    backend.row(box.y + 4).should contain("Item 3")
    backend.row(box.y + 5).should contain("Item 4")
    search.at(box, box.x + 4, box.y + 4).should eq(hits[3])
    search.at(box, box.x + 4, box.y + 5).should eq(hits[4])
    search.at(box, box.x + 4, box.y + 6).should be_nil
  end

  it "keeps a description-only match visible beyond the first clause on a narrow card" do
    hit = PreferencesSearch::Hit.new(0, 0, "Clipboard", "General", "general clipboard",
      description: "Copy text — remote terminals use OSC 52 for the system clipboard")
    search = PreferencesSearch.new([hit])
    "osc".each_char do |char|
      search.edit(Termisu::Event::Key.new(Termisu::Input::Key.from_char(char), char: char))
    end
    box = Rect.new(0, 0, 26, 10)
    backend = MemoryBackend.new(box.w, box.h)
    search.render(Screen.new(backend), box, standalone: false)
    y = box.bottom - 3
    backend.row(y).should contain("OSC 52")
    backend.fg_at(backend.row(y).index!("OSC"), y).should eq(Theme.focus_gold)
  end

  it "marks each matching word in the label, path and original description" do
    hit = PreferencesSearch::Hit.new(0, 0, "Line numbers", "Appearance › Display",
      "appearance display line numbers", description: "Show the Gutter")
    search = PreferencesSearch.new([hit])
    "LINE display gutter".each_char do |char|
      search.edit(Termisu::Event::Key.new(Termisu::Input::Key.from_char(char), char: char))
    end
    box = Rect.new(0, 0, 60, 12)
    backend = MemoryBackend.new(box.w, box.h)
    search.render(Screen.new(backend), box, standalone: false)
    [{4, "Line"}, {4, "Display"}, {9, "Gutter"}].each do |y, word|
      x = backend.row(y).index!(word)
      word.size.times { |i| backend.fg_at(x + i, y).should eq(Theme.focus_gold) }
    end
  end
end

describe PreferencesSearch do
  it "retains distinct aliases and suppresses paths already matched by description" do
    hits = [
      PreferencesSearch::Hit.new(0, 0, "A", "shared", aliases: "copy"),
      PreferencesSearch::Hit.new(0, 1, "B", "other", aliases: "copy"),
      PreferencesSearch::Hit.new(0, 2, "C", "shared", description: "Copy text"),
    ]
    search = PreferencesSearch.new(hits)
    "COPY".each_char do |char|
      search.edit(Termisu::Event::Key.new(Termisu::Input::Key.from_char(char), char: char))
    end
    search.matches.should eq([hits[2], hits[1]])
  end
end

describe PreferencesSearch do
  it "keeps alias-only results last and restores every field when the query clears" do
    hits = [
      PreferencesSearch::Hit.new(0, 0, "Sound", "General", "audio", "editor mode"),
      PreferencesSearch::Hit.new(1, 0, "Keys", "Editing", "editor keys", "mode"),
      PreferencesSearch::Hit.new(1, 1, "Navigation", "Editing", "editor nav", description: "Select the mode"),
      PreferencesSearch::Hit.new(2, 0, "Mode", "Other", "editor mode"),
    ]
    search = PreferencesSearch.new(hits)
    "editor mode".each_char do |ch|
      search.edit(Termisu::Event::Key.new(Termisu::Input::Key.from_char(ch), char: ch))
    end
    search.matches.map(&.label).should eq(%w[Mode Navigation Sound])
    "editor mode".size.times { search.edit(Termisu::Event::Key.new(Termisu::Input::Key::Backspace)) }
    search.matches.should eq(hits)
    search.selected.should eq(hits.first)
  end
end
