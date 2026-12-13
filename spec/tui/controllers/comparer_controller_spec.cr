require "../../support/tui_probes"
require "../../spec_helper"
require "../../support/fake_host"
require "file_utils"

include Gori::Tui

private COMPARER_CTL_CA = File.tempname("gori-comparer-ctl-ca")
Spec.after_suite { FileUtils.rm_rf(COMPARER_CTL_CA) }

private def with_comparer_controller(&)
  root = File.tempname("gori-comparer-ctl")
  Dir.mkdir_p(root)
  project = Gori::ProjectRegistry.new(root).temp("comparer")
  session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
    Gori::Proxy::Tls::CertAuthority.load_or_create(COMPARER_CTL_CA), Gori::Verbs.registry, project)
  begin
    yield ComparerController.new(FakeHost.new(session))
  ensure
    session.close
    FileUtils.rm_rf(root) if Dir.exists?(root)
  end
end

describe "ComparerController#body_hint" do
  it "names the two picks, not the diff keys, while neither side is picked" do
    with_comparer_controller do |ctl|
      ctl.view.blank?.should be_true
      hint = ctl.footer_text
      hint.should contain(":Pick flow A")
      hint.should contain(":Pick flow B")
      hint.should contain("Esc:Strip")
      hint.should_not contain("h-scroll")
      hint.should_not contain("req|res")
    end
  end
end

describe "temporary comparisons on project exit" do
  it "counts named and populated comparisons even while a blank session is active" do
    with_comparer_controller do |ctl|
      ctl.temporary_session_count.should eq(0)
      ctl.view.name = "authored comparison"
      ctl.comparer_new
      ctl.temporary_session_count.should eq(1)
      ctl.view.set_slot(:a, ComparerSlot.from_exchange("repeater", "GET", "http://example.test/", nil, nil, nil, nil))
      ctl.comparer_new
      ctl.temporary_session_count.should eq(2)
    end
  end
end

# The arrows point at the chips they pick: `←` REQ, `→` RES. Both used to toggle, so `→` on
# RES jumped left.
describe "ComparerController ←/→" do
  it "selects REQ on ← and RES on →, staying put when already there" do
    with_comparer_controller do |ctl|
      left = Termisu::Event::Key.new(Termisu::Input::Key::Left)
      right = Termisu::Event::Key.new(Termisu::Input::Key::Right)
      ctl.view.pane.should eq(:response)
      ctl.handle_body_key(right).should be_true
      ctl.view.pane.should eq(:response)
      ctl.handle_body_key(left).should be_true
      ctl.view.pane.should eq(:request)
      ctl.handle_body_key(left).should be_true
      ctl.view.pane.should eq(:request)
      ctl.handle_body_key(right).should be_true
      ctl.view.pane.should eq(:response)
    end
  end
end
