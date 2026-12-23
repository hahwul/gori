require "../spec_helper"
require "../support/overlay_harness"

include Gori::Tui

private alias SC = Gori::SmugglingConfirm
private alias Key = Termisu::Input::Key

private def answer(status : Int32) : Gori::Repeater::Result
  Gori::Repeater::Result.new("HTTP/1.1 #{status} X\r\nContent-Length: 0\r\n\r\n".to_slice, nil, nil, 1_i64)
end

private def report(verdict : SC::Verdict) : SC::Report
  report = SC::Report.new(SC::Target.new(SC::Technique::ClTe, "https", "a.test", 443, {false, false}))
  report.verdict = verdict
  9.times { report.other.normal.add(answer(200)) }
  18.times { report.other.after.add(answer(200)) }
  report.other.attacks = 6
  return report unless verdict.severity
  2.times { report.same.after.add(answer(404)) }
  report.same.normal.add(answer(200))
  report.same.attacks = report.same.hits = 2
  report.attack = report.follow_up = SC::Exchange.new("GET / HTTP/1.1\r\n\r\n".to_slice, answer(404))
  report
end

private def card_for(verdict : SC::Verdict) : SmugglingReportOverlay
  SmugglingReportOverlay.new(report(verdict), arm_after: Time::Span.zero)
end

private def drawn(card : SmugglingReportOverlay, area = Rect.new(0, 0, 80, 24)) : MemoryBackend
  backend = MemoryBackend.new(area.w, area.h)
  card.render(Screen.new(backend), area)
  backend
end

describe SmugglingReportOverlay do
  it "shows the verdict and both comparisons, the hit marked" do
    b = drawn(SmugglingReportOverlay.new(report(SC::Verdict::ConnectionOnly)))
    b.contains?("SMUGGLING CL.TE · YOUR CONNECTION ONLY").should be_true
    b.contains?("a.test").should be_true
    b.contains?("AFTER ATTACK").should be_true
    b.contains?("200 ×18").should be_true
    b.contains?("404 ×2  ≠").should be_true
  end

  it "saves on Enter and opens the Repeater on r, by the action the open-site reads" do
    card = card_for(SC::Verdict::Confirmed)
    drawn(card)
    h = OverlayHarness.new(card)
    h.press(Key::Enter).should eq(:closed)
    h.commits.should eq(1)
    card.action.should eq(SmugglingReportOverlay::Action::Save)

    card = card_for(SC::Verdict::Confirmed)
    drawn(card)
    OverlayHarness.new(card).press(Key::LowerR, 'r').should eq(:closed)
    card.action.should eq(SmugglingReportOverlay::Action::Repeater)
  end

  it "ignores a key that was meant for the pane below, but not Esc" do
    card = SmugglingReportOverlay.new(report(SC::Verdict::Confirmed), arm_after: 1.minute)
    h = OverlayHarness.new(card)
    h.press(Key::Enter).should eq(:open)
    drawn(card)
    h.press(Key::Enter).should eq(:open)
    h.press(Key::LowerR, 'r').should eq(:open)
    h.commits.should eq(0)
    h.press(Key::Escape).should eq(:closed)
  end

  it "offers neither save nor Repeater when nothing was reproduced, and shows the note" do
    r = report(SC::Verdict::NotReproduced)
    r.note = "The target refused every attack with 400."
    card = SmugglingReportOverlay.new(r, arm_after: Time::Span.zero)
    drawn(card).contains?("refused every attack with 400").should be_true
    keys = card.shortcut_hints.plain
    keys.should_not contain("Save")
    keys.should_not contain("Repeater")
    h = OverlayHarness.new(card)
    h.press(Key::LowerR, 'r').should eq(:open)
    h.press(Key::Enter).should eq(:closed)
    h.commits.should eq(0)
  end

  it "fits an 80x24 terminal's body, and says so when it cannot" do
    drawn(SmugglingReportOverlay.new(report(SC::Verdict::ConnectionOnly)), Rect.new(0, 0, 76, 16)).contains?("same connection").should be_true
    drawn(SmugglingReportOverlay.new(report(SC::Verdict::ConnectionOnly)), Rect.new(0, 0, 50, 16)).contains?("larger window").should be_true
  end
end
