require "../spec_helper"
require "../support/memory_backend"
require "../support/overlay_harness"
require "../support/saml_fixture"

include Gori::Tui

private alias Key = Termisu::Input::Key

private SHELL_80X24 = Rect.new(2, 4, 76, 18)

private def picker(xml = SamlFixture.xml, holds : RepeaterView::SamlHolds = :original, redirect = false, name_id = "", last : String? = nil)
  SamlAttackPicker.new(RepeaterView::SamlAttackSource.new(xml, holds, redirect, name_id, last))
end

private def type(h : OverlayHarness, text : String) : Nil
  text.each_char { |c| h.press(Key.from_char(c), char: c) }
end

private def drawn(ov : Overlay, area = SHELL_80X24) : MemoryBackend
  b = MemoryBackend.new(80, 24)
  ov.render(Screen.new(b), area)
  b
end

describe SamlAttackPicker do
  it "shows every variant, the count and the whole note at 80x24" do
    ov = picker
    b = drawn(ov)
    Gori::Saml::ATTACK_NAMES.each { |name| b.contains?(name).should be_true, name }
    b.contains?("7 of 9 fit").should be_true
    b.contains?("empty keeps the original user").should be_true
    b.contains?("accepted if the server only checks one").should be_true # past the row's `;`
    b.contains?("Replaces DECODED. Undo brings the original back.").should be_true
  end

  it "types into NameID, letters j and k included, and rebuilds the variants" do
    ov = picker
    h = OverlayHarness.new(ov, area: SHELL_80X24)
    type(h, "jk")
    ov.name_id.should eq("jk")
    ov.selected.should eq(0)
    SamlFixture.name_ids(ov.selected_attack.not_nil!.xml.not_nil!).should eq(["jk"])
    # The comment variant needs a name the signed one begins with.
    ov.attacks.last.xml.should be_nil
  end

  it "builds once for a paste, before an Enter that follows it" do
    ov = picker
    ov.batching = true
    h = OverlayHarness.new(ov, area: SHELL_80X24)
    type(h, "admin")
    SamlFixture.name_ids(ov.attacks[1].xml.not_nil!).should_not contain("admin")
    ov.batch_ended
    SamlFixture.name_ids(ov.attacks[1].xml.not_nil!).should contain("admin")
  end

  it "opens on the variant picked last, with the name typed then" do
    ov = picker(name_id: "admin", last: "forged-last")
    ov.selected_attack.not_nil!.name.should eq("forged-last")
    ov.name_id.should eq("admin")
  end

  it "keeps the card up on a variant that does not fit, by key and by click" do
    ov = picker
    h = OverlayHarness.new(ov, area: SHELL_80X24)
    ov.set_selected(6)
    h.press(Key::Enter)
    h.open?.should be_true
    h.commits.should eq(0)
    h.status.should eq("does not fit: the Response itself is not signed")
    box = ov.overlay_box(SHELL_80X24).not_nil!
    h.click(box.x + 5, box.y + SamlAttackPicker::LIST_TOP + 7)
    h.open?.should be_true
    h.commits.should eq(0)
    h.click(box.x + 5, box.y + SamlAttackPicker::LIST_TOP + 1)
    h.commits.should eq(1)
    ov.selected_attack.not_nil!.name.should eq("forged-first")
  end

  it "says why there is nothing to pick, and Enter does nothing" do
    ov = picker(SamlFixture.xml(signature: ""))
    h = OverlayHarness.new(ov, area: SHELL_80X24)
    b = drawn(ov)
    b.contains?("neither the Response nor its Assertion is signed").should be_true
    b.contains?("fit").should be_false
    h.press(Key::Enter)
    h.commits.should eq(0)
    h.open?.should be_true
    h.press(Key::Escape)
    h.open?.should be_false
    drawn(picker(SamlFixture.xml(signature: ""), redirect: true)).contains?("signs the URL").should be_true
  end

  it "says what a pick replaces once DECODED holds a variant" do
    drawn(picker(holds: :edited)).contains?("Your edits are replaced; undo returns them.").should be_true
    drawn(picker(holds: :variant)).contains?("Undo returns the variant in DECODED now.").should be_true
  end

  it "builds for the name typed in the same batch before a click picks" do
    ov = picker
    ov.batching = true
    h = OverlayHarness.new(ov, area: SHELL_80X24)
    type(h, "admin")
    box = ov.overlay_box(SHELL_80X24).not_nil!
    h.click(box.x + 5, box.y + SamlAttackPicker::LIST_TOP + 1)
    h.commits.should eq(1)
    SamlFixture.name_ids(ov.selected_attack.not_nil!.xml.not_nil!).should contain("admin")
  end

  it "shows a captured name that holds a `;`, and stays quick with a very long one" do
    drawn(picker(SamlFixture.xml(name: "a&amp; b.c"))).contains?(%("a&amp; b<!---->.c")).should be_true
    ov = picker(SamlFixture.xml(name: "漢" * 20_000 + ".x"))
    ov.set_selected(8)
    Time.measure { drawn(ov) }.should be < 1.second # over ten seconds when all of it was wrapped
  end

  it "scrolls the list on a short screen and refuses one too small" do
    ov = picker
    area = Rect.new(0, 0, 80, 12)
    ov.set_selected(8)
    b = drawn(ov, area)
    b.contains?("nameid-comment").should be_true
    b.contains?("signature-removed").should be_false
    ov.overlay_box(Rect.new(0, 0, 80, 4)).should be_nil
    ov.overlay_box(Rect.new(0, 0, 40, 20)).should be_nil
  end
end
