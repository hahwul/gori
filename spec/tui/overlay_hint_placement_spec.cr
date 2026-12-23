require "../support/unit"

# WHERE a modal's key hint is allowed to live.
#
# The shell already draws the open modal's `shortcut_hints` in the bottom status strip
# (`Runner#key_hints` → `Overlay.footer`), so a card that also painted a hint band was
# showing the same advice twice — and the two copies had drifted, because only one of them
# was the method every other surface reads. Six forms carried a literal that no longer
# matched their own `shortcut_hints`, one of them with a `←/›` typo that could not be seen from the
# method at all.
#
# The rule that replaced them: a modal states KEYS in `shortcut_hints` and nowhere else. What a card
# may still say on a band is what the operator cannot infer from the form itself — a match
# preview, a format rule, a refusal.
#
# Two placements are deliberately NOT covered here:
#   · the degraded "needs a larger window · esc to close" line, which draws from `area` when
#     the card cannot be drawn at all. It is the only thing on screen, so it names its escape.
#   · a per-row affordance like a cycler's `‹/›`, which marks the key where the key applies.
describe "Overlay key hints" do
  it "are not painted onto the card by any modal" do
    dir = File.join(__DIR__, "..", "..", "src", "gori", "tui")
    # Vocabulary that only ever appears in a KEY hint. `esc to close` is absent on purpose:
    # it belongs to the degraded line, which draws from `area` and is exempt below.
    keyish = /esc cancel|esc close|esc saves|↵ save|↑\/↓ field|←\/→/
    offenders = [] of String
    glob_files(dir, "*.cr").sort.each do |path|
      src = File.read(path)
      next unless src.matches?(/< (?:\w*Overlay|\w*Picker|ListCard)\b/) || src.includes?("def shortcut_hints : HintRow")
      src.should_not match(/^    def hint : String$/m)
      src.should_not match(/(?:shortcut_hints|HintRow\.new).*?\.draw\(screen,\s*box\./)
      src.lines.each_with_index do |line, i|
        # `box.` is what makes it a band on the DRAWN card; the degraded line uses `area.`.
        if line.matches?(/\b(?:hints|hint_row|footer)\.draw\(screen,\s*box\./)
          offenders << "#{File.basename(path)}:#{i + 1}"
        end
        next unless line.matches?(/screen\.text\(\s*box\./)
        next unless line.matches?(keyish)
        offenders << "#{File.basename(path)}:#{i + 1}"
      end
    end
    offenders.should be_empty
  end

  it "uses the shared Options label on forms that cycle choices" do
    dir = File.join(__DIR__, "..", "..", "src", "gori", "tui")
    %w[
      colormarker_rule_overlay custom_rule_overlay extract_rule_overlay
      mine_config_overlay oast_provider_overlay rewriter_rule_overlay
      scope_rule_overlay sequence_config_overlay
    ].each do |name|
      src = File.read(File.join(dir, "#{name}.cr"))
      body = src[/def shortcut_hints : HintRow.*?\n    end/m].not_nil!
      body.should match(/form_hints\(.*options:|HintRow\.options\(/), name
    end
  end
end
