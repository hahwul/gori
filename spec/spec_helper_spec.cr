require "./spec_helper"

describe SpecResourceIdentity do
  it "distinguishes live resources without expanding them inside a failed expectation" do
    first = IO::Memory.new("first")
    second = IO::Memory.new("second")
    failure = expect_raises(Spec::AssertionFailed) { second.should be(first) }
    message = failure.message.not_nil!
    message.should contain("#<IO::Memory:0x#{first.object_id.to_s(16)}>")
    message.should contain("#<IO::Memory:0x#{second.object_id.to_s(16)}>")
    {first, "detail"}.pretty_inspect.should contain(%("detail"))
  end

  it "shows the concrete type of an overlay held through its base class" do
    dialog = Gori::Tui::ConfirmDialog.new("Confirm", "Continue?")
    overlays = [dialog] of Gori::Tui::Overlay
    overlays.pretty_inspect.should eq("[#<Gori::Tui::ConfirmDialog:0x#{dialog.object_id.to_s(16)}>]")
  end

  it "uses the same short representation for a store nested in a value" do
    with_store do |store|
      [store].pretty_inspect.should eq("[#<Gori::Store:0x#{store.object_id.to_s(16)}>]")
    end
  end
end
