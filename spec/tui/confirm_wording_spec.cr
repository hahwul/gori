require "../support/unit"

# How a confirm dialog is DRESSED, which had split into two conventions.
#
# `ConfirmDialog` renders both strings verbatim — the heading through `Frame.card`, the
# button through `render_button` — so the two spellings really did reach the screen. Eleven
# dialogs shouted an uppercase noun over a lowercase button (`DELETE ISSUE` / `delete`),
# matching every card title in gori; six newer ones used sentence case with a capitalised
# button (`Delete rule` / `Delete`), which also put a `Delete` next to the `cancel` that
# `ConfirmDialog` supplies by default — mixed case inside one dialog.
#
# The rule: the heading names the subject in caps, the buttons are lowercase verbs.
describe "confirm dialog wording" do
  root = File.join(__DIR__, "..", "..", "src", "gori", "tui")

  it "uses uppercase headings and lowercase button verbs" do
    offenders = [] of String
    glob_files(root, "**", "*.cr").sort.each do |path|
      File.open(path) do |file|
        file.each_line.with_index(1) do |line, n|
          if m = line.match(/\bconfirm\("([^"]+)"/)
            heading = m[1]
            # Only literal headings are checkable here.
            unless heading.includes?("\#{") || heading == heading.upcase
              offenders << "#{path}:#{n} — heading: #{heading}"
            end
          end
          line.scan(/(?:confirm|cancel)_label: "([^"]+)"/) do |match|
            label = match[1]
            offenders << "#{path}:#{n} — button: #{label}" unless label == label.downcase
          end
        end
      end
    end
    offenders.should be_empty
  end
end
