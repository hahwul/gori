require "../support/tui_probes"
require "../spec_helper"
require "../support/memory_backend"
require "../support/overlay_harness"

include Gori::Tui

describe EventDetailOverlay do
  it "scrolls the full multiline snapshot and only copies displayed fields" do
    message = "first line\n\n" + ("한글 event " * 80) + "\nlast line"
    row = Gori::Store::EventRow.new(17_i64, 100_i64, "agent", "agent_action", "info", message,
      actor: "mcp", actor_label: "test client", payload: "internal only")
    overlay = EventDetailOverlay.new(row)
    h = OverlayHarness.new(overlay, area: Rect.new(0, 0, 58, 16))
    h.assert_chrome(OverlayKind::EventDetail, "EVENT DETAIL")
    h.rendered?("#17").should be_true
    h.rendered?("test client").should be_true
    h.rendered?("first line").should be_true
    h.rendered?("last line").should be_false
    h.press(Termisu::Input::Key::End)
    h.rendered?("last line").should be_true
    overlay.copy_text.should end_with(message)
    overlay.copy_text.should_not contain("internal only")
    h.press(Termisu::Input::Key::Escape).should eq(:closed)
  end
end
