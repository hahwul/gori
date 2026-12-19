require "../spec_helper"
require "../support/memory_backend"

include Gori::Tui

private def display_rule(name = "", replacement = "b", unknown_target : String? = nil)
  Gori::Store::MatchRule.new(1_i64, true, Gori::Store::RuleTarget::Request,
    Gori::Store::RulePart::Head, "a", replacement, name: name,
    scope: Gori::Store::RuleScope::Global, overridden: true, unknown_target: unknown_target)
end

private def draw_rules(rect : Rect, rule : Gori::Store::MatchRule)
  backend = MemoryBackend.new(rect.right + 20, rect.bottom)
  RewriterView.new.render(Screen.new(backend), rect, [rule], 0, 0, 1, :list, true,
    TextArea.new(""), ReadPane.new(wrap: true))
  backend
end

describe RewriterView do
  it "keeps the override, side and operation badges inside narrow offset cards" do
    (6..32).each do |width|
      rect = Rect.new(3, 1, width, 8)
      backend = draw_rules(rect, display_rule("한글"))
      backend.row(3)[rect.right - 1..].should eq("│" + " " * 20)
    end
  end

  it "does not present a future target as a request" do
    line = draw_rules(Rect.new(0, 0, 90, 8), display_rule(unknown_target: "future")).row(2)
    line.should_not contain("REQ")
    line.should contain("future")
  end

  it "excludes both hairlines from rule cells, including on a scrolled page" do
    view = RewriterView.new
    rect = Rect.new(4, 3, 80, 20)
    list = view.layout(rect).first
    view.row_at(rect, list.x, list.y + 1, 4, 10).should be_nil
    view.row_at(rect, list.right - 1, list.y + 1, 4, 10).should be_nil
    view.row_at(rect, list.x + 1, list.y + 1, 4, 10).should eq(4)
  end

  it "has no hit targets where the view is too narrow to draw" do
    view = RewriterView.new
    rect = Rect.new(3, 2, 5, 12)
    view.row_at(rect, 4, 4, 0, 20).should be_nil
    view.sub_row_at(rect, 4, 4, 0, 20).should be_nil
    view.sub_at(rect, 4, 2, :rules).should be_nil
    view.rules_gauge_row_at(rect, 7, 5, 20).should be_nil
    view.gauge_row_at(rect, 7, 5, 20).should be_nil
    view.pane_at(rect, 4, 4).should be_nil
    view.list_row_capacity(rect).should eq(0)
    view.sub_row_capacity(rect).should eq(0)
  end
end

describe "Rewriter row text" do
  it "matches a single final clip for long ASCII, combined, wide and control text" do
    ["x", "e\u0301", "한", "👩‍💻", "\t"].each do |glyph|
      rule = display_rule(replacement: glyph * 500)
      full = Gori::Rules.describe(rule)
      full.should eq("a → " + glyph * 500)
      (19..41).each do |width|
        rect = Rect.new(0, 0, width, 8)
        row = draw_rules(rect, rule)
        expected = MemoryBackend.new(width, 1)
        screen = Screen.new(expected)
        start = 18
        screen.text(start, 0, full, Theme.text, width: width - start - 1)
        row.cluster_grid[2][start...width - 1].should eq(expected.cluster_grid[0][start...width - 1])
      end
    end
  end

  it "masks retained values and identifies disabled rows even with a timestamp" do
    now = Time.utc
    rows = ["short", "abcdPRIVATEwxyz"].map do |value|
      Gori::Bindings::Row.new("LABEL", 1_i64, "", "info", false, value, now, "team")
    end
    backend = MemoryBackend.new(80, 8)
    RewriterView.new.render_bindings(Screen.new(backend), Rect.new(0, 0, 80, 8), rows, 0, 0, true, now)
    backend.row(2).should contain("•••••")
    backend.row(3).should contain("abcd…15…wxyz")
    backend.contains?("short").should be_false
    backend.contains?("PRIVATE").should be_false
    backend.row(3).should contain("rule off")
  end

  it "clears the rules count anchor on either other tab" do
    view = RewriterView.new
    rect = Rect.new(0, 0, 80, 9)
    screen = Screen.new(MemoryBackend.new(80, 9))
    [:bindings, :extract].each do |tab|
      view.render(screen, rect, [display_rule], 0, 0, 1, :list, true, TextArea.new(""), ReadPane.new)
      view.meta_x.should_not be_nil
      if tab == :bindings
        view.render_bindings(screen, rect, Array(Gori::Bindings::Row).new, 0, 0, true, Time.utc)
      else
        view.render_extract(screen, rect, Array(Gori::Store::ExtractRule).new, Set(String).new, 0, 0, true)
      end
      view.meta_x.should be_nil
    end
  end
end
