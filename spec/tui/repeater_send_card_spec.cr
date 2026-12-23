require "../spec_helper"
require "../support/memory_backend"
require "../support/overlay_harness"

include Gori::Tui

private alias Key = Termisu::Input::Key
private alias Mode = RepeaterSendCard::Mode

private SHELL_80X24 = Rect.new(2, 4, 76, 18)

private def rows(one : String? = nil, timing : String? = nil) : Array(RepeaterSendCard::Row)
  [
    RepeaterSendCard::Row.new(:separately, 's', "Separately", "each on its own connection"),
    RepeaterSendCard::Row.new(:one_connection, 'o', "One connection", "one after another", one),
    RepeaterSendCard::Row.new(:at_once, 'a', "At once", "a race"),
    RepeaterSendCard::Row.new(:timing, 't', "Timing A vs B", "which is slower", timing),
  ]
end

private def drawn(card : RepeaterSendCard, area = SHELL_80X24) : MemoryBackend
  MemoryBackend.new(80, 24).tap { |b| card.render(Screen.new(b), area) }
end

private def harness(card : RepeaterSendCard) : OverlayHarness
  drawn(card)
  OverlayHarness.new(card, area: SHELL_80X24)
end

describe RepeaterSendCard do
  it "says what goes where, and every way to send it" do
    b = drawn(RepeaterSendCard.new(3, "https://a.test", rows))
    b.contains?("SEND 3 SUB-TABS").should be_true
    b.contains?("→ https://a.test").should be_true
    ["Separately", "One connection", "At once", "Timing A vs B"].each { |name| b.contains?(name).should be_true, name }
    b.contains?("not on screen").should be_false
  end

  it "says how many of the marked sub-tabs the filter hides" do
    drawn(RepeaterSendCard.new(3, "https://a.test", rows, hidden: 2)).contains?("2 of them not on screen").should be_true
  end

  it "sends separately on a bare Enter" do
    card = RepeaterSendCard.new(2, "https://a.test", rows)
    h = harness(card)
    h.press(Key::Enter).should eq(:closed)
    card.mode.should eq(Mode::Separately)
    h.commits.should eq(1)
  end

  it "picks by letter, by arrow and by click" do
    card = RepeaterSendCard.new(2, "https://a.test", rows)
    harness(card).press(Key::LowerA, 'a').should eq(:closed)
    card.mode.should eq(Mode::AtOnce)

    card = RepeaterSendCard.new(2, "https://a.test", rows)
    h = harness(card)
    h.press(Key::Down)
    h.press(Key::Enter).should eq(:closed)
    card.mode.should eq(Mode::OneConnection)

    card = RepeaterSendCard.new(2, "https://a.test", rows)
    harness(card).click_in_box(6, 6).should eq(:closed)
    card.mode.should eq(Mode::Timing)
  end

  it "says why a mode cannot be used, in its row and when it is picked" do
    card = RepeaterSendCard.new(3, "https://a.test", rows(timing: "compares exactly 2 sub-tabs"))
    drawn(card).contains?("compares exactly 2 sub-tabs").should be_true
    h = harness(card)
    h.press(Key::LowerT, 't').should eq(:open)
    h.commits.should eq(0)
    h.status.should eq("Timing A vs B: compares exactly 2 sub-tabs")
  end

  it "opens on the remembered mode, unless this set cannot use it" do
    RepeaterSendCard.new(2, "x", rows, selected: Mode::AtOnce).mode.should eq(Mode::AtOnce)
    RepeaterSendCard.new(2, "x", rows(one: "HTTP/1.1 only"), selected: Mode::OneConnection).mode.should eq(Mode::Separately)
  end

  # `^R` and Enter in one input burst: the card is up but no frame has shown it.
  it "sends nothing before it has been drawn" do
    h = OverlayHarness.new(RepeaterSendCard.new(2, "https://a.test", rows), area: SHELL_80X24)
    h.press(Key::Enter).should eq(:open)
    h.press(Key::LowerA, 'a').should eq(:open)
    h.commits.should eq(0)
  end

  it "cancels on esc" do
    h = harness(RepeaterSendCard.new(2, "https://a.test", rows))
    h.press(Key::Escape).should eq(:closed)
    h.commits.should eq(0)
  end
end
