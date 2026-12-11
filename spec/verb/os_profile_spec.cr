require "../spec_helper"

include Gori::Verb

describe Gori::Verb::OsProfile do
  it "resolves explicit profile names" do
    OsProfile.resolve("darwin").should eq(OsProfile::Os::Darwin)
    OsProfile.resolve("linux").should eq(OsProfile::Os::Linux)
    OsProfile.resolve("windows").should eq(OsProfile::Os::Windows)
  end

  it "resolves auto/unknown to the build's native default" do
    OsProfile.resolve("auto").should eq(OsProfile::COMPILE_DEFAULT)
    OsProfile.resolve("nonsense").should eq(OsProfile::COMPILE_DEFAULT)
  end

  it "offers the HTTP/2 toggles on Alt+V in the Windows profile" do
    overrides = OsProfile.overrides_for(OsProfile::Os::Windows)
    expected = [Chord.new("v", alt: true), Chord.new("v", ctrl: true)]
    overrides["repeater.toggle-http2"].should eq(expected)
    overrides["fuzz.toggle-http2"].should eq(expected)
    OsProfile.overrides_for(OsProfile::Os::Darwin).should be_empty
    OsProfile.overrides_for(OsProfile::Os::Linux).should be_empty
  end

  it "reads the active profile from Settings.keymap_os" do
    prev = Gori::Settings.keymap_os
    begin
      Gori::Settings.keymap_os = "windows"
      OsProfile.active.should eq(OsProfile::Os::Windows)
    ensure
      Gori::Settings.keymap_os = prev
    end
  end
end
