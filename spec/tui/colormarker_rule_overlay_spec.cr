require "../spec_helper"
require "../support/memory_backend"

include Gori::Tui

private def key(k : Termisu::Input::Key, shift = false) : Termisu::Event::Key
  mods = shift ? Termisu::Input::Modifier::Shift : Termisu::Input::Modifier::None
  Termisu::Event::Key.new(k, mods)
end

private def typing(ch : Char) : Termisu::Event::Key
  Termisu::Event::Key.new(Termisu::Input::Key::LowerA, char: ch)
end

describe ColormarkerRuleOverlay do
  it "defaults a new rule to yellow, full-row, this project" do
    ov = ColormarkerRuleOverlay.adding
    ov.color.should eq("yellow")
    ov.style.full?.should be_true # creation offers full even though PARSING falls back to strip
    ov.scope.project?.should be_true
    ov.condition.should be_empty
    ov.editing?.should be_false
    ov.edit_id.should be_nil
  end

  it "seeds from an existing rule and remembers the scope it was opened at" do
    rule = Gori::Store::ColorRule.new(7_i64, true, "status:5xx",
      "red", Gori::Store::MarkerStyle::Strip, "prod",
      scope: Gori::Store::RuleScope::Global)
    ov = ColormarkerRuleOverlay.editing(rule)
    ov.name.should eq("prod")
    ov.condition.should eq("status:5xx")
    ov.color.should eq("red")
    ov.style.strip?.should be_true
    ov.scope.global?.should be_true
    ov.edit_id.should eq(7_i64)
    # The scope the form OPENED at, so a commit can tell an edit from a re-home.
    ov.edit_scope.should eq(Gori::Store::RuleScope::Global)
  end

  it "cycles colour and style with ←/→" do
    ov = ColormarkerRuleOverlay.adding
    2.times { ov.handle_key(key(Termisu::Input::Key::Down)) } # name → scope → colour
    ov.handle_key(key(Termisu::Input::Key::Right))
    ov.color.should eq("green") # yellow → green
    ov.handle_key(key(Termisu::Input::Key::Left))
    ov.color.should eq("yellow")
    ov.handle_key(key(Termisu::Input::Key::Down)) # → style
    ov.handle_key(key(Termisu::Input::Key::Right))
    ov.style.strip?.should be_true
  end

  # Validity lives on the engine so the TUI, CLI and MCP cannot disagree about what is legal.
  # These are the three refusals, each of which would otherwise fail SILENTLY.
  describe "#valid?" do
    it "refuses an empty condition" do
      ov = ColormarkerRuleOverlay.adding
      ov.valid?.should be_false
      ov.invalid_reason.should eq("enter a condition")
    end

    it "refuses a condition that matches every flow" do
      ov = ColormarkerRuleOverlay.new(match_filter: "host:")
      ov.valid?.should be_false
      ov.invalid_reason.not_nil!.should start_with("`host:` is not a value that field takes")
    end

    # `size:` used to be refused here as a field "this backend never implements". It is a
    # History QL field, a colour rule speaks History QL, and the store tier answers it.
    it "accepts a QL field the row projection cannot answer" do
      ColormarkerRuleOverlay.new(match_filter: "size:>10000").valid?.should be_true
      ColormarkerRuleOverlay.new(match_filter: "body:secret").valid?.should be_true
    end

    it "refuses a field neither compiler implements" do
      ov = ColormarkerRuleOverlay.new(match_filter: "szie:>10000")
      ov.valid?.should be_false
      ov.invalid_reason.should contain("unknown field `szie:`")
    end

    it "accepts a real condition" do
      ColormarkerRuleOverlay.new(match_filter: "status:5xx AND -host:cdn").valid?.should be_true
    end
  end

  describe "↹ on the condition row" do
    it "completes the token under the caret and stays on the row" do
      ov = ColormarkerRuleOverlay.new(match_filter: "sta")
      4.times { ov.handle_key(key(Termisu::Input::Key::Down)) } # → when:
      ov.handle_key(key(Termisu::Input::Key::Tab)).should eq(:stay)
      ov.condition.should eq("status:")
      # still on the condition row — one more character proves the focus did not move
      ov.handle_key(typing('5'))
      ov.condition.should eq("status:5")
    end

    # The other half, and the reason the arm is guarded rather than unconditional: with
    # nothing to complete ↹ must mean what it means on every other row.
    it "moves to the next field when there is nothing to complete" do
      ov = ColormarkerRuleOverlay.new(match_filter: "host:acme ")
      4.times { ov.handle_key(key(Termisu::Input::Key::Down)) }
      ov.handle_key(key(Termisu::Input::Key::Tab))
      ov.condition.should eq("host:acme ") # untouched
      # focus moved to Save, so ↵ commits rather than editing text
      ov.handle_key(key(Termisu::Input::Key::Enter)).should eq(:commit)
    end

    it "never claims ⇧↹, so there is always a keyboard way back up" do
      ov = ColormarkerRuleOverlay.new(match_filter: "sta")
      4.times { ov.handle_key(key(Termisu::Input::Key::Down)) }
      ov.handle_key(key(Termisu::Input::Key::BackTab, true))
      ov.condition.should eq("sta") # not completed
      # back on style:, so ←/→ cycles instead of typing
      ov.handle_key(key(Termisu::Input::Key::Right))
      ov.style.strip?.should be_true
    end
  end

  it "builds a candidate rule carrying every field" do
    ov = ColormarkerRuleOverlay.new(name: "n", match_filter: "host:a.test",
      color: "blue", style: "strip", scope: "global")
    cand = ov.candidate_rule
    cand.name.should eq("n")
    cand.match_filter.should eq("host:a.test")
    cand.color.should eq("blue")
    cand.style.strip?.should be_true
    cand.scope.global?.should be_true
    cand.enabled?.should be_true # the preview asks "what WOULD this paint"
  end

  # The preview looks the candidate up by `{id, scope}` to find which rules resolve AHEAD of it,
  # and the two stores number independently — both count from 1 — so a project rule #1 whose
  # scope cycler had been flipped to global was looked up as GLOBAL #1 and previewed against the
  # wrong slice of the list. The rule is still where it was opened until the commit re-homes it.
  it "keeps the OPENED scope as the candidate's identity when the cycler moves" do
    ov = ColormarkerRuleOverlay.new(match_filter: "host:a.test", scope: "project",
      edit_id: 1_i64, edit_scope: Gori::Store::RuleScope::Project)
    ov.set_selected(ColormarkerRuleOverlay::ROW_SCOPE)
    ov.adjust(1)
    ov.scope.global?.should be_true                 # the cycler moved — that IS the re-home request
    ov.candidate_rule.scope.global?.should be_false # …but the rule is still where it lives

    # Adding has no opened scope, so the cycler's value is all there is.
    add = ColormarkerRuleOverlay.new(match_filter: "host:a.test", scope: "global")
    add.candidate_rule.scope.global?.should be_true
  end

  it "asks for a preview only when a match-relevant field changes" do
    ov = ColormarkerRuleOverlay.new(match_filter: "host:a")
    asked = 0
    ov.on_preview = ->(_r : Gori::Store::ColorRule) { asked += 1; "matches 1 of 1" }
    # The first keystroke primes the signature against the seeded condition — the form must
    # preview what it OPENED with, not wait for an edit.
    ov.handle_key(key(Termisu::Input::Key::Down))
    asked.should eq(1)

    # Navigating and cycling do not rescan: neither the colour nor the style is in the
    # signature, because neither changes which flows match.
    3.times { ov.handle_key(key(Termisu::Input::Key::Down)) } # scope → colour → style → when
    ov.handle_key(key(Termisu::Input::Key::Up))               # back to style
    ov.handle_key(key(Termisu::Input::Key::Right))            # cycle it
    asked.should eq(1)

    # Editing the condition does.
    ov.handle_key(key(Termisu::Input::Key::Down)) # → when
    ov.handle_key(typing('b'))
    ov.condition.should eq("host:ab")
    asked.should eq(2)
  end

  it "renders, and a click picks the row it drew" do
    ov = ColormarkerRuleOverlay.new(match_filter: "host:a.test")
    backend = MemoryBackend.new(100, 20)
    area = Rect.new(0, 0, 100, 20)
    ov.render(Screen.new(backend), area)
    backend.contains?("ADD COLOUR RULE").should be_true
    backend.contains?("colour:").should be_true
    backend.contains?("style:").should be_true
    backend.contains?("Save rule").should be_true

    box = ov.overlay_box(area).not_nil!
    # the colour row is the third (name, scope, colour)
    ov.handle_click(area, box.x + 5, box.y + 2 + ColormarkerRuleOverlay::ROW_COLOR).should eq(:stay)
    ov.handle_key(key(Termisu::Input::Key::Right))
    ov.color.should eq("green")
    # a click on the Save row commits
    ov.handle_click(area, box.x + 5, box.y + 2 + ColormarkerRuleOverlay::ROW_SAVE).should eq(:commit)
  end

  it "shows the completable fields while the condition row has focus" do
    ov = ColormarkerRuleOverlay.adding
    4.times { ov.handle_key(key(Termisu::Input::Key::Down)) }
    backend = MemoryBackend.new(100, 20)
    ov.render(Screen.new(backend), Rect.new(0, 0, 100, 20))
    # No token to complete yet, so the band teaches the language: a sample of the fields this
    # backend knows, and — the part the old band could never show — the operators. It listed
    # `USEFUL_FIELDS` and nothing else, so "paint everything EXCEPT" was invisible on the surface
    # where a standing rule makes that mistake permanent. The full field list moved to Help's
    # Query page; `QuerySuggest.cold_hint`'s own spec pins the wording, this one pins that the
    # band renders it.
    backend.contains?("host:").should be_true
    backend.contains?("path:").should be_true
    backend.contains?("-term excludes").should be_true
  end

  it "cancels on esc" do
    ColormarkerRuleOverlay.adding.handle_key(key(Termisu::Input::Key::Escape)).should eq(:cancel)
  end

  # Deleting a custom colour deliberately does NOT rewrite the rules that name it — they keep
  # the reference and fall back to a visible default, so re-adding the colour restores them.
  # The editor has to honour that: `idx` answers 0 for a value it cannot find, so a rule with a
  # dangling colour used to open showing `red`, and saving it after touching only the NAME or
  # the CONDITION wrote `red` to the store — the cascade the delete had just promised not to do,
  # triggered by an unrelated edit.
  describe "a colour the picker does not offer" do
    it "survives opening and committing the form untouched" do
      prev = Gori::Settings.colormarker_colors
      begin
        Gori::Settings.colormarker_colors = [] of Gori::Settings::ColormarkerColor
        rule = Gori::Store::ColorRule.new(1_i64, true, "host:acme.test", "hotpink",
          Gori::Store::MarkerStyle::Full, "mine")
        ov = ColormarkerRuleOverlay.editing(rule)
        ov.color.should eq("hotpink")
        # …and it is a real option, so cycling off it can come back rather than stranding the
        # operator on a vocabulary that no longer contains what they had.
        ov.color_options.should contain("hotpink")
      ensure
        Gori::Settings.colormarker_colors = prev
      end
    end

    it "shows the SAME caveat the CLI and MCP report, and only when there is one" do
      # `Colormarker.advise`'s own contract is that all three surfaces say these word for word.
      # This form was the one that never said them at all: it drew a match count and a
      # completion band and nothing about what the condition actually means.
      quiet = MemoryBackend.new(100, 24)
      ColormarkerRuleOverlay.new(match_filter: "method:GET")
        .render(Screen.new(quiet), Rect.new(0, 0, 100, 24))
      quiet.contains?("⚠").should be_false # a condition with no caveat spends no row on one

      noisy = MemoryBackend.new(100, 24)
      ColormarkerRuleOverlay.new(match_filter: "host:alpha.test")
        .render(Screen.new(noisy), Rect.new(0, 0, 100, 24))
      # Word for word what `gori run colormarker add` prints on STDERR and MCP returns in
      # `notes`, as far as the card is wide enough to draw it.
      Gori::Colormarker.advise("host:alpha.test").first
        .should start_with("`host:` is a substring here")
      noisy.contains?("⚠ `host:` is a substring here").should be_true
    end

    it "re-previews when the SCOPE row is cycled, not only the condition" do
      # `candidate_rule` feeds the scope to `Colormarker.rules_ahead`, which answers a different
      # set of rules-ahead for a global candidate than for a project one. Gated on the condition
      # alone, `→` on the scope row left the band showing the other scope's number — the exact
      # stale answer `rules_ahead` exists to remove, arriving by the back door.
      seen = [] of Gori::Store::RuleScope
      ov = ColormarkerRuleOverlay.new(match_filter: "host:a")
      ov.on_preview = ->(r : Gori::Store::ColorRule) { seen << r.scope; "matched 1 of 1 recent flows" }
      area = Rect.new(0, 0, 100, 24)
      ov.render(Screen.new(MemoryBackend.new(100, 24)), area)
      seen.map(&.label).should eq(["project"])

      ov.set_selected(ColormarkerRuleOverlay::ROW_SCOPE)
      ov.handle_key(key(Termisu::Input::Key::Right))
      ov.render(Screen.new(MemoryBackend.new(100, 24)), area)
      seen.map(&.label).should eq(["project", "global"])

      # …and still only on a real change: a redraw at the same scope and condition re-scans nothing.
      ov.render(Screen.new(MemoryBackend.new(100, 24)), area)
      seen.size.should eq(2)
    end

    it "leads with the count, which an ellipsis would otherwise eat" do
      # The card is capped at RULE_FORM_W and these sentences are longer, so a trailing
      # "(+1 more)" is the first thing clipped — and "there is another caveat" is exactly the
      # part that must not go missing.
      backend = MemoryBackend.new(100, 24)
      ColormarkerRuleOverlay.new(match_filter: "host:a status:401")
        .render(Screen.new(backend), Rect.new(0, 0, 100, 24))
      Gori::Colormarker.advise("host:a status:401").size.should eq(2)
      backend.contains?("⚠ 2 caveats · ").should be_true
    end

    it "yields its caveat row to the fields on a card too short for one" do
      # `rule_form_box` shrinks with the terminal, and at the floor that row IS a field. The
      # caveat must give way rather than overwrite one.
      backend = MemoryBackend.new(80, 13)
      ColormarkerRuleOverlay.new(match_filter: "host:alpha.test")
        .render(Screen.new(backend), Rect.new(0, 0, 80, 13))
      backend.contains?("[ Save rule ]").should be_true
      backend.contains?("⚠ `host:` is a substring here").should be_true

      floor = MemoryBackend.new(80, 12)
      ColormarkerRuleOverlay.new(match_filter: "host:alpha.test")
        .render(Screen.new(floor), Rect.new(0, 0, 80, 12))
      floor.contains?("[ Save rule ]").should be_true # the form still opens at its floor
      floor.contains?("⚠").should be_false
    end

    it "offers a registered custom colour without duplicating it" do
      prev = Gori::Settings.colormarker_colors
      begin
        Gori::Settings.colormarker_colors = [Gori::Settings::ColormarkerColor.new("hotpink", "#ff69b4")]
        rule = Gori::Store::ColorRule.new(1_i64, true, "host:acme.test", "hotpink",
          Gori::Store::MarkerStyle::Full, "mine")
        ov = ColormarkerRuleOverlay.editing(rule)
        ov.color.should eq("hotpink")
        ov.color_options.count("hotpink").should eq(1)
      ensure
        Gori::Settings.colormarker_colors = prev
      end
    end
  end

  it "looks up hosts once per host token and uses the displayed result on Tab" do
    calls = [] of String
    ov = ColormarkerRuleOverlay.new(match_filter: "status:200")
    ov.on_hosts = ->(prefix : String) { calls << prefix; ["example.test"] }
    ov.set_selected(ColormarkerRuleOverlay::ROW_WHEN)
    field = ov.text_fields.last
    ov.suggestions
    calls.should be_empty
    field.set("-host:ex")
    3.times { ov.suggestions.should contain("-host:example.test") }
    ov.handle_key(key(Termisu::Input::Key::Tab))
    ov.condition.should eq("-host:example.test")
    calls.should eq(["ex"])
    field.set("host:")
    ov.suggestions
    calls.should eq(["ex", ""])
  end

  it "advances past an already complete token and revalidates changed text" do
    ov = ColormarkerRuleOverlay.new(match_filter: "method:GET")
    ov.valid?.should be_true
    ov.set_selected(ColormarkerRuleOverlay::ROW_WHEN)
    ov.handle_key(key(Termisu::Input::Key::Tab))
    ov.on_save_row?.should be_true
    ov.text_fields.last.set("host:")
    ov.valid?.should be_false
    ov.text_fields.last.set("host:example")
    ov.invalid_reason.should be_empty
  end

  it "keeps the selected name when a peer reorders or removes custom colours" do
    old = Gori::Settings.colormarker_colors
    begin
      colors = %w[sky mint].map { |name| Gori::Settings::ColormarkerColor.new(name, "#445566") }
      Gori::Settings.colormarker_colors = colors
      ov = ColormarkerRuleOverlay.new(color: "sky")
      Gori::Settings.colormarker_colors = colors.reverse
      ov.color.should eq("sky")
      ov.set_selected(ColormarkerRuleOverlay::ROW_COLOR)
      ov.adjust(-1)
      ov.color.should eq("mint")
      Gori::Settings.colormarker_colors = colors.first(1)
      ov.candidate_rule.color.should eq("mint")
      ov.color_options.count("mint").should eq(1)
    ensure
      Gori::Settings.colormarker_colors = old
    end
  end

  it "clips long wide colour names and style samples inside the card" do
    ov = ColormarkerRuleOverlay.new(color: "하늘" * 100)
    ov.set_selected(ColormarkerRuleOverlay::ROW_COLOR)
    [44, 52, 120].each do |width|
      area = Rect.new(0, 0, width, 24)
      box = ov.overlay_box(area).not_nil!
      backend = MemoryBackend.new(width, 24)
      ov.render(Screen.new(backend), area)
      [ColormarkerRuleOverlay::ROW_COLOR, ColormarkerRuleOverlay::ROW_STYLE].each do |row|
        backend.row(box.y + 2 + row)[box.right - 1..].strip.should eq("│")
      end
    end
  end
end
