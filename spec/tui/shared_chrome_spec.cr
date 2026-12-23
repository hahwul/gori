require "../support/settings"
require "../../src/gori/tui/frame"
require "../support/memory_backend"

include Gori::Tui

# One traversal for the source guards. Keep only violations so other specs
# in the same process can release the source buffers after each file.
private class ChromeAudit
  class_getter current : ChromeAudit { new }

  getter border_meta = [] of String
  getter option_cycles = [] of String
  getter modal_insets = [] of String
  getter add_hints = [] of String
  getter scroll_gauges = [] of String
  getter label_case = [] of String
  getter right_clusters = [] of String
  getter title_counts = [] of String
  getter trailing_bars = [] of String

  def initialize
    root = File.join(__DIR__, "..", "..", "src", "gori", "tui")
    paths = glob_files(root, "**", "*.cr").sort
    raise "No TUI sources found" if paths.empty?
    paths.each do |path|
      name = File.basename(path)
      source = File.read(path)
      check_insets(name, source)
      source.each_line.with_index(1) do |line, n|
        check_line(name, line, n)
      end
    end
  end

  private def check_insets(name, source)
    # ConfirmDialog sizes to its contents. Its area limit is a ceiling.
    return if name == "confirm_dialog.cr"
    return unless body = source[/def overlay_box.*?\n    end/m]?
    body.each_line do |line|
      if line.matches?(/\{area\.w - (?!4\b)\d+,|\{area\.h - (?!2\b)\d+,/)
        @modal_insets << "#{name} — #{line.strip}"
      end
    end
  end

  private def check_line(name, line, n)
    return unless line.matches?(/screen\.(text|cell)|a to add|SUB|PANE_LABELS|PAGE_LABELS|\.size|▎/)
    check_border(name, line, n)
    check_labels(name, line, n)
    check_positions(name, line, n)
  end

  private def check_border(name, line, n)
    if name != "frame.cr" && line.matches?(/screen\.text/)
      # A list row at a derived y can place its own right-aligned metadata.
      if line.matches?(/\.right\s*-\s*meta\./) && line.matches?(/,\s*\w+\.y\s*,/)
        @border_meta << "#{name}:#{n}"
      end
      if line.includes?("‹/›") &&
         !(name == "colormarker_rule_overlay.cr" && line.includes?("\" ‹/›\", Theme.muted, bg) if row_sel"))
        @option_cycles << "#{name}:#{n}"
      end
    end
  end

  private def check_labels(name, line, n)
    if line.matches?(/a to add/) && !line.matches?(/press a to add/)
      @add_hints << "#{name}:#{n} — #{line.strip}"
    end
    if line.matches?(/screen\.cell/) && (line.includes?("'▲'") || line.includes?("'▼'") || line.includes?("'↕'"))
      @scroll_gauges << "#{name}:#{n}"
    end
    if line.matches?(/^\s+(SUBTABS|SUB_LABELS|PANE_LABELS|PAGE_LABELS|SUBS)\s*=\s*\[/)
      line.scan(/"([^"]+)"/) do |m|
        label = m[1]
        @label_case << "#{name}:#{n} — #{label}" unless label[0].uppercase? && label != label.upcase
      end
    end
  end

  private def check_positions(name, line, n)
    # The per-row cluster in probe_view is outside the filter bar.
    if name != "probe_view.cr" && line.matches?(/^\s+rx -= \w+\.size \+ \d/)
      @right_clusters << "#{name}:#{n} — #{line.strip}"
    end
    if line.matches?(/\.size/)
      inline = line.matches?(/Frame\.card\([^,]+,\s*[^,]+,\s*"[^"]*#\{[^}]*\.size[^}]*\}/)
      bound = line.matches?(/^\s*\w*title\w* = "[^"]*#\{[^}]*\.size[^}]*\}/)
      @title_counts << "#{name}:#{n} — #{line.strip}" if inline || bound
    end
    if line.matches?(/▎/) && line.matches?(/"[^"]*\S\s*▎"/)
      @trailing_bars << "#{name}:#{n} — #{line.strip}"
    end
  end
end

# `frame.cr` owns the card chrome — the rounded card, the tee'd divider, the scroll gauge, the
# annotation that rides a top border. The workbench tabs (Repeater, Fuzzer, Discover, Miner,
# Sequencer, …) had always drawn through it. The policy and settings pages had not: they
# hand-rolled the same three devices per file, and the copies drifted.
#
# These examples pin the two drifts that were measurable in source, so the next card added to
# this family inherits the shared geometry instead of a fresh copy of it.
describe "shared card chrome" do
  root = File.join(__DIR__, "..", "..", "src", "gori", "tui")

  it "puts no hand-rolled border annotation where Frame.border_meta belongs" do
    # The tell: a `screen.text` positioned by `rect.right - meta.size - N` — the right-aligned
    # meta each card used to place itself. Six files carried one, with five different guard
    # constants (+10 / +14 / +16 / +18 / +20) for the same layout, so sibling cards dropped
    # their count at different widths. None of the numbers was derived from the title they
    # were protecting; `Frame.border_meta` derives it.
    ChromeAudit.current.border_meta.should be_empty
  end

  it "leaves the ‹/› cycler to Frame.option_cycle" do
    # Three dialects had grown for one control: the full strip (four rule forms, byte-identical
    # private copies), the lit value alone (OAST provider, the Scope form's `kind:` row), and a
    # value with the cue in its own colour drawn on every row whether focused or not (Miner,
    # Sequencer, Probe active, Compact, Discover). The middle one is the costly one — a form
    # whose entire first question is "include or exclude?" showed only the current answer.
    #
    # Colormarker's colour row is the sole exception and draws its own: each option carries a
    # hue swatch, which no generic renderer can place. It is required to spell the cue the
    # same way, which is what this check enforces for it.
    ChromeAudit.current.option_cycles.should be_empty
  end

  it "insets every modal from the body by the same margin" do
    # Eight overlays sat `area.w - 6` / `area.h - 4` against everyone else's `- 4` / `- 2`, and
    # the group was not a group: a one-line name prompt shared the wider margin with the export
    # sheet. It showed most where it mattered least to have it — the Rewriter stub editor opens
    # FROM the Rewriter rule form, so on any terminal narrower than 78 the card jumped in by a
    # column on each side when you pressed ↵ on `response:`.
    # Scoped to `overlay_box`, which is where a modal states its CARD geometry. The same
    # `area.w - N` shape appears in three other places that are not that: a confirm dialog
    # sized to its own text, a "terminal too small" degraded card, and a row-count fit — and
    # holding those to a card's margin would be meaningless.
    ChromeAudit.current.modal_insets.should be_empty
  end

  it "gives every add/edit-one-rule form the same card" do
    # Six forms for one kind of task, reached from adjacent tabs. Opening two in a row must not
    # resize the card under the operator, so all six take their width and floors from the
    # `RULE_FORM_*` constants rather than a number typed into their own `overlay_box`.
    forms = %w[
      rewriter_rule_overlay colormarker_rule_overlay custom_rule_overlay
      extract_rule_overlay scope_rule_overlay oast_provider_overlay
    ]
    offenders = [] of String
    # A form with no `overlay_box` of its own takes `FormOverlay`'s, held to the same rule below.
    base = File.read(File.join(root, "overlay.cr"))[/class FormOverlay\b.*?def overlay_box.*?\n    end/m]
    sources = forms.map { |name| {name, File.read(File.join(root, "#{name}.cr"))} }
    sources << {"FormOverlay", base}
    sources.each do |name, src|
      body = src[/def overlay_box.*?\n    end/m]?
      next if body.nil? && src.matches?(/< (Extract)?FormOverlay\b/)
      body ||= ""
      # Not "does it use the right constants" — the whole computation belongs to
      # `Overlay.rule_form_box`, so the form should state only its ROW COUNT and whether it
      # carries a preview band. A form that spells any of the arithmetic here has started its
      # own copy, which is where the six drifted apart the first time.
      unless body.matches?(/Overlay\.rule_form_box\(area, (ROW_COUNT|row_count)(, preview: (true|preview\?))?\)/)
        offenders << "#{name}: overlay_box does not delegate to Overlay.rule_form_box"
      end
      offenders << "#{name}: re-derives card arithmetic" if body.includes?("area.w -") || body.includes?("area.h -")
    end
    offenders.should be_empty
  end

  it "phrases an add-me-something empty state one way" do
    # Five spellings for one sentence, split by which file drew it: the Project panes wrote
    # `(no vars — a to add)` in parentheses with a bare key, the tab views wrote
    # `no rules — press a to add` without them. Same list, same absence, same instruction.
    ChromeAudit.current.add_hints.should be_empty
  end

  it "leaves the scroll affordance to Frame.scroll_gauge" do
    # The Settings theme list painted ▲ / ▼ / ↕ into its own last interior column — an
    # affordance no other list in gori had, which said "there is more" without saying how
    # much, and cost a column the swatch wanted. The gauge answers both on the hairline.
    ChromeAudit.current.scroll_gauges.should be_empty
  end
end

describe Gori::Tui::Frame do
  describe ".border_meta" do
    # 40 wide, title ` SCOPE ` from x+2 → the title ends at x + 2 + 5 + 2 = x + 9.
    card = Rect.new(0, 0, 40, 10)

    it "right-aligns the annotation two cells inside the card's right edge" do
      backend = MemoryBackend.new(40, 10)
      x = Frame.border_meta(Screen.new(backend), card, "SCOPE", "7 rules")
      # The run is ` 7 rules ` (padded like the card title and every badge), 9 cells ending at
      # x = 37 — two clear of the edge, where `Frame.card` puts its right border and corner.
      # So the text itself sits at 30, and cell 37 is the trailing space that keeps it off the
      # hairline resuming behind it.
      backend.row(0)[30, 7].should eq("7 rules")
      backend.row(0)[29].should eq(' ')
      backend.row(0)[37].should eq(' ')
      x.should eq(Frame.border_meta_x(card, "7 rules"))
    end

    it "draws nothing rather than landing on the title" do
      # A card too narrow to hold both drops the meta — the title is the one that must survive,
      # since it says WHAT the card is. The hand-rolled versions clamped instead, which is how
      # a count could end up written over the title's last letters.
      backend = MemoryBackend.new(40, 10)
      narrow = Rect.new(0, 0, 14, 10)
      Frame.border_meta(Screen.new(backend), narrow, "HOST OVERRIDES", "12 entries")
      backend.contains?("12 entries").should be_false
    end

    it "ignores an empty annotation" do
      backend = MemoryBackend.new(40, 10)
      Frame.border_meta(Screen.new(backend), card, "SCOPE", "")
      backend.contains?("SCOPE").should be_false # nothing drawn at all — card() draws the title
    end
  end

  describe ".option_cycle" do
    it "draws the whole strip when there is room for it" do
      # The point of a strip: the alternatives are visible without pressing anything.
      backend = MemoryBackend.new(60, 4)
      Frame.option_cycle(Screen.new(backend), 0, 0, 60, Theme.panel,
        "kind:", ["include", "exclude"], 0, false)
      backend.row(0).should contain("include")
      backend.row(0).should contain("exclude")
    end

    it "falls back to the chosen value alone when the strip will not fit" do
      # `MAX_REQ_CHOICES` is eight numbers plus `uncapped`; on a narrow card the strip would
      # run off the row. The fallback is a WIDTH decision made here, which is what lets every
      # caller use one renderer — the Miner and Sequencer configs used to hard-code it.
      backend = MemoryBackend.new(30, 4)
      opts = ["uncapped", "100", "250", "500", "1000", "2500", "5000", "10000"]
      Frame.option_cycle(Screen.new(backend), 0, 0, 30, Theme.panel,
        "max requests:", opts, 2, false)
      backend.row(0).should contain("250")
      backend.row(0).should_not contain("uncapped")
      backend.row(0).should_not contain("10000")
    end

    it "shows the ‹/› cue only while the row has focus" do
      # Several forms drew it on every row at once, which advertises keys that do nothing
      # unless that row is the selected one.
      focused = MemoryBackend.new(60, 4)
      Frame.option_cycle(Screen.new(focused), 0, 0, 60, Theme.panel,
        "kind:", ["include", "exclude"], 0, true)
      focused.row(0).should contain("‹/›")

      resting = MemoryBackend.new(60, 4)
      Frame.option_cycle(Screen.new(resting), 0, 0, 60, Theme.panel,
        "kind:", ["include", "exclude"], 0, false)
      resting.row(0).should_not contain("‹/›")
    end

    it "reserves room for the cue, so focusing a row cannot push the strip off the edge" do
      # A width that fits the strip but NOT the strip plus the cue must take the fallback,
      # or selecting the row would silently truncate the last option.
      opts = ["alpha", "bravo", "charlie"]
      # label 5 + 1, strip = 7 + 7 + 9 = 23 → 29; the cue is 4 more.
      backend = MemoryBackend.new(40, 4)
      Frame.option_cycle(Screen.new(backend), 0, 0, 31, Theme.panel,
        "kind:", opts, 1, true)
      backend.row(0).should contain("bravo")
      backend.row(0).should_not contain("charlie")
    end

    it "returns the x past what it drew, for a caller placing something after it" do
      # The Colormarker style row puts a live sample two cells past the cycler and used to
      # re-derive that x from the label width, the option padding and the cue width.
      backend = MemoryBackend.new(60, 4)
      stop = Frame.option_cycle(Screen.new(backend), 0, 0, 60, Theme.panel,
        "style:", ["full row", "strip"], 0, false)
      # "style:" (6) + 1 + " full row " (10) + " strip " (7) = 24
      stop.should eq(24)
    end
  end
end

# The sub-tab strip is the same chrome on six tabs, and its labels are drawn VERBATIM
# (`Chrome.render_tab_strip`), so three spellings reached the screen: Project shouted
# `DESCRIPTION`/`SCOPE`, the Rewriter whispered `rules`/`extract`, and the other four used
# Title Case. Moving between tabs, the same strip in the same place read three ways.
describe "fixed sub-tab strip labels" do
  it "are Title Case everywhere" do
    ChromeAudit.current.label_case.should be_empty
  end
end

# The last of the hand-rolled chrome: a right-anchored run of bare text chips on a filter bar,
# a count baked into a card TITLE, and the `▎` marker used as a trailing glyph.
describe "the last hand-rolled chrome" do
  it "leaves the filter bar's right cluster to Frame.right_text_chain" do
    # Four views wrote this out — History (`count · s scope · f:follow · N marked`), Sitemap
    # (`… g:fold …`), and the bare pair in Issues and Probe. The tell is the hand-rolled
    # right-to-left cursor: `rx = rect.right - 1` followed by `rx -= …`. They had already
    # drifted on the gap, stepping TWO columns after the count and ONE between the chips in
    # the same method.
    ChromeAudit.current.right_clusters.should be_empty
  end

  it "keeps counts out of card titles" do
    # A count in the title makes the title's WIDTH a moving target, and two views derive a
    # badge's `min_x` from exactly that width — so the chrome shifted as the number gained a
    # digit. `Frame.border_meta` is the slot, right-aligned and independent of the title.
    ChromeAudit.current.title_counts.should be_empty
  end

  it "uses ▎ as a leading marker, never a trailing one" do
    # Every list in gori writes `▎` in the row's marker column. History's preview titles were
    # the one place it followed its label instead.
    ChromeAudit.current.trailing_bars.should be_empty
  end
end
