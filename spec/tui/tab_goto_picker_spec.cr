require "../support/settings"
require "../../src/gori/tui/tab_goto_picker"
require "../support/memory_backend"

include Gori::Tui

# The `0` card is the one place an operator meets the whole tab catalog, so what it says about
# a tab that is off the bar is the whole of what "off the bar" means to them. It used to say
# `·`, a muted label and the literal word "hidden" — the vocabulary of the tab-HIDING feature
# the nine slots replaced, about a tab that opens on the very next keypress.
#
# These are rendering assertions on purpose: the defect was never in what the card DID (↵
# always worked on every row) but in how it read. MemoryBackend records chars + fg, which is
# exactly the pair that was lying.
describe TabGotoPicker do
  area = Rect.new(0, 1, 100, 24)

  # The shape Runner#open_tab_goto builds: the bar in its own order, then everything off it.
  rows = [
    TabGotoPicker::Row.new(:history, "History", 1, Chrome.tab_summary(:history)),
    TabGotoPicker::Row.new(:project, "Project", 2, Chrome.tab_summary(:project)),
    TabGotoPicker::Row.new(:decoder, "Decoder", nil, Chrome.tab_summary(:decoder)),
    TabGotoPicker::Row.new(:jwt, "JWT", nil, Chrome.tab_summary(:jwt)),
  ]

  render = ->(picker : TabGotoPicker, a : Rect) do
    backend = MemoryBackend.new(a.w, a.y + a.h)
    picker.render(Screen.new(backend), a)
    backend
  end

  it "offers to clear only when the shortcut removes the whole filter" do
    picker = TabGotoPicker.new(rows)
    "zzz".each_char { |c| picker.query_char(c) }
    b = render.call(picker, Rect.new(0, 0, 32, 10))
    b.contains?("No matching tabs").should be_true
    b.contains?("Ctrl+U   Clear filter").should be_true
    picker.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Left))
    b = render.call(picker, area)
    b.contains?("Clear filter").should be_false
    b.contains?("Esc   Close picker").should be_true
    picker.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::End))
    picker.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerU, Termisu::Input::Modifier::Ctrl))
    picker.query.should be_empty
    picker.entry_count.should eq(rows.size)
  end

  it "gives an off-bar row the same ink as a slotted one" do
    picker = TabGotoPicker.new(rows)
    backend = render.call(picker, area)
    box = picker.overlay_box(area).not_nil!
    top = box.y + FilterPickerOverlay::LIST_OFFSET
    label_x = box.x + 6
    # Row 0 is selected (the cursor opens on the first row here), so compare the two UNselected
    # ones: a slotted `Project` and an off-bar `Decoder`. Same ink, or the card is grading them.
    backend.fg_at(label_x, top + 1).should eq(Theme.text)
    backend.fg_at(label_x, top + 2).should eq(Theme.text)
    backend.fg_at(label_x, top + 2).should_not eq(Theme.muted)
  end

  it "says nothing at all about a row with no digit" do
    picker = TabGotoPicker.new(rows)
    backend = render.call(picker, area)
    box = picker.overlay_box(area).not_nil!
    top = box.y + FilterPickerOverlay::LIST_OFFSET
    backend.row(top).should contain("1:") # the digit that reaches it
    backend.row(top + 2).should_not contain("hidden")
    backend.row(top + 2)[box.x + 3].should eq(' ') # no `·` placeholder either
  end

  it "carries each tab's one line, a step under its own label" do
    picker = TabGotoPicker.new(rows)
    backend = render.call(picker, area)
    box = picker.overlay_box(area).not_nil!
    top = box.y + FilterPickerOverlay::LIST_OFFSET
    summary_x = box.x + 6 + TabGotoPicker::LABEL_W + 1
    backend.row(top + 2).should contain(Chrome.tab_summary(:decoder))
    # The dim is per COLUMN — summary under label — on an off-bar row as much as a slotted one.
    backend.fg_at(summary_x, top + 2).should eq(Theme.muted)
    backend.fg_at(box.x + 6, top + 2).should eq(Theme.text)
  end

  it "filters on the summary, not just the name" do
    picker = TabGotoPicker.new(rows)
    "hash".each_char { |c| picker.query_char(c) }
    picker.entry_count.should eq(1)
    picker.selected_sym.should eq(:decoder) # `hash` appears only in Decoder's line
  end

  it "finds a tab by what other tools call it, from the start of that name only" do
    picker = TabGotoPicker.new(rows)
    "base64".each_char { |c| picker.query_char(c) }
    picker.selected_sym.should eq(:decoder) # in Chrome::TAB_KEYWORDS, not in the name or line
    TabGotoPicker.alias?(:fuzzer, "intru").should be_true
    TabGotoPicker.alias?(:fuzzer, "mat").should be_false    # the middle of "automate"
    TabGotoPicker.alias?(:target, "crawler").should be_true # Discover's name, on Target's row
  end

  it "ranks a row its own text matches ahead of one only a synonym found" do
    pair = [
      TabGotoPicker::Row.new(:repeater, "Repeater", 1, Chrome.tab_summary(:repeater)),
      TabGotoPicker::Row.new(:rewriter, "Rewriter", nil, Chrome.tab_summary(:rewriter)),
    ]
    picker = TabGotoPicker.new(pair)
    "repl".each_char { |c| picker.query_char(c) } # "replace" in Rewriter's line, "replay" a Repeater synonym
    picker.selected_sym.should eq(:rewriter)
    picker.entry_count.should eq(2)
  end

  # A summary can carry another tab's name — Project's line is "targets, scope and project
  # settings" and Project is row 1 — so folding summaries into the haystack made `target`
  # select PROJECT, and ↵ went there. The query a reader is most likely to type for Target.
  it "puts a name match ahead of a row that only matched on its summary" do
    # NOT `rows` — an assignment inside a spec block rewrites the enclosing local, and the
    # fixture above is shared with every example after this one.
    pair = [
      TabGotoPicker::Row.new(:project, "Project", 1, Chrome.tab_summary(:project)),
      TabGotoPicker::Row.new(:target, "Target", 2, Chrome.tab_summary(:target)),
    ]
    picker = TabGotoPicker.new(pair)
    "target".each_char { |c| picker.query_char(c) }
    picker.entry_count.should eq(2) # Project still matches — it is just not first
    picker.selected_sym.should eq(:target)
    # …and the same for the prefixes on the way there, which is what typing looks like. `t`
    # alone is left out on purpose: both NAMES carry it, so Project leading is the bar order
    # answering, not the summary.
    %w[ta tar targ].each do |q|
      p2 = TabGotoPicker.new(pair)
      q.each_char { |c| p2.query_char(c) }
      p2.selected_sym.should eq(:target)
    end
  end

  it "still answers to a slot digit" do
    picker = TabGotoPicker.new(rows)
    picker.query_char('2')
    picker.selected_sym.should eq(:project)
  end

  it "folds the summary away rather than cutting it on a narrow card" do
    narrow = Rect.new(0, 1, 34, 24)
    picker = TabGotoPicker.new(rows)
    box = picker.overlay_box(narrow).not_nil!
    picker.summary_w(box).should eq(0)
    backend = render.call(picker, narrow)
    top = box.y + FilterPickerOverlay::LIST_OFFSET
    backend.row(top).should contain("History") # the label keeps the whole row
    backend.row(top).should_not contain("every request")
  end

  # A tab added to the catalog without a line would render a blank column and nobody would
  # notice — the card draws fine either way. This is the gate that makes the omission loud.
  it "has a line for every catalog tab, none of them over the column" do
    Chrome::TABS.each do |(sym, label)|
      summary = Chrome.tab_summary(sym)
      summary.should_not be_empty
      Screen.display_width(label).should be <= TabGotoPicker::LABEL_W
      # 58-wide card: ▎ + gap + digit(3) + label(11) + gap, and a gutter before the frame.
      Screen.display_width(summary).should be <= TabGotoPicker::WIDE_W - 6 - TabGotoPicker::LABEL_W - 3
    end
  end
end

describe TabGotoPicker, "pinning" do
  it "holds the edited tab across a digit reassignment until the filter changes" do
    picker = TabGotoPicker.new([TabGotoPicker::Row.new(:project, "Project", 1),
                                TabGotoPicker::Row.new(:history, "History", 2)])
    picker.query_char('1')
    picker.refresh_rows([TabGotoPicker::Row.new(:history, "History", 1),
                         TabGotoPicker::Row.new(:project, "Project", nil)])
    picker.selected_sym.should eq(:project)
    picker.query.should eq("1")
    picker.backspace
    picker.query_char('1')
    picker.selected_sym.should eq(:history)
  end

  it "reserves only Ctrl+S and never changes a layout on paste or an empty result" do
    picker = TabGotoPicker.new([TabGotoPicker::Row.new(:history, "History", 1)])
    calls = [] of Symbol
    picker.on_pin = ->(row : TabGotoPicker::Row) { calls << row.sym; "changed" }
    key = Termisu::Input::Key::LowerS
    pin = Termisu::Event::Key.new(key, Termisu::Input::Modifier::Ctrl)
    picker.takes_pasted?(pin).should be_false
    picker.handle_key(Termisu::Event::Key.new(key, char: 's'))
    picker.query.should eq("s")
    picker.handle_key(Termisu::Event::Key.new(key, Termisu::Input::Modifier::Alt))
    calls.should be_empty
    picker.handle_key(pin).should eq(:stay)
    picker.query_char('z')
    picker.handle_key(pin).should eq(:stay)
    calls.should eq([:history])
  end
end

describe TabGotoPicker do
  it "keeps name, summary and alias ranks stable through repeated edits" do
    entries = [
      TabGotoPicker::Row.new(:notes, "Notes", nil),
      TabGotoPicker::Row.new(:project, "Project", 1, "Organizer"),
      TabGotoPicker::Row.new(:theme, "Organizer", 2, "Preview"),
      TabGotoPicker::Row.new(:help, "Organize help", nil),
    ]
    original = entries.dup
    picker = TabGotoPicker.new(entries)
    2.times do
      " ORG ".each_char { |ch| picker.query_char(ch) }
      picker.entry_count.should eq(4)
      [:theme, :help, :project, :notes].each_with_index do |sym, index|
        picker.set_selected(index)
        picker.selected_sym.should eq(sym)
      end
      5.times { picker.backspace }
      picker.selected_sym.should eq(:notes)
    end
    entries.should eq(original)
  end

  it "matches slots and literal numbers without losing the text ranking" do
    entries = [
      TabGotoPicker::Row.new(:help, "Help", nil, "메모 3:"),
      TabGotoPicker::Row.new(:notes, "메모", 3),
      TabGotoPicker::Row.new(:files, "Files", 12, "Page ３"),
    ]
    picker = TabGotoPicker.new(entries)
    " 3:  메모 ".each_char { |ch| picker.query_char(ch) }
    picker.entry_count.should eq(2)
    picker.selected_sym.should eq(:notes)
    ["12", "03", "3::", "٣"].each do |query|
      other = TabGotoPicker.new(entries)
      query.each_char { |ch| other.query_char(ch) }
      other.entry_count.should eq(0)
    end
    literal = TabGotoPicker.new(entries)
    literal.query_char('３')
    literal.selected_sym.should eq(:files)
  end

  it "ranks a lowercased Unicode label before the same text in a summary" do
    picker = TabGotoPicker.new([
      TabGotoPicker::Row.new(:project, "Other", 1, "İ 한글"),
      TabGotoPicker::Row.new(:help, "İ 한글", 2),
    ])
    "i\u0307 한글".each_char { |ch| picker.query_char(ch) }
    picker.selected_sym.should eq(:help)
    picker.entry_count.should eq(2)
  end

  it "clears the previous highlight and number when redrawing on the same screen" do
    picker = TabGotoPicker.new([
      TabGotoPicker::Row.new(:help, "Help", 9),
      TabGotoPicker::Row.new(:notes, "Notes", 1),
    ])
    area = Rect.new(0, 0, 70, 16)
    box = picker.overlay_box(area).not_nil!
    backend = MemoryBackend.new(area.w, area.h)
    screen = Screen.new(backend)
    y = box.y + FilterPickerOverlay::LIST_OFFSET
    picker.render(screen, area)
    backend.row(y).should contain("9:")
    picker.refresh_rows([TabGotoPicker::Row.new(:help, "Help", nil),
                         TabGotoPicker::Row.new(:notes, "Notes", 1)])
    picker.set_selected(1)
    picker.render(screen, area)
    backend.row(y).should_not contain("9:")
    backend.bg_at(box.x + 2, y).should eq(Theme.panel)
    backend.bg_at(box.x + 2, y + 1).should eq(Theme.accent_bg)
  end
end
