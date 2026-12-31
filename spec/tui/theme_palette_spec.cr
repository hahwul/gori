require "../support/unit"
require "../../src/gori/error"
require "../../src/gori/tui/theme"

include Gori::Tui

describe Theme do
  it "chooses the same contrast inks on either side of the threshold" do
    Theme.ink_on(Color.rgb(154, 154, 154)).should eq(Color.from_hex("#111111"))
    Theme.ink_on(Color.rgb(152, 152, 152)).should eq(Color.from_hex("#fafafa"))
  end
end

describe Theme do
  it "cycles marker hues in both directions across palette changes" do
    saved = Theme.active_name
    %w[goriday goridark].each do |name|
      Theme.apply(name)
      Theme.marker_hue(-7).should eq(Theme.syn_string)
      Theme.marker_hue(12).should eq(Theme.syn_header)
    end
  ensure
    Theme.apply(saved) if saved
  end
end

describe Theme do
  it "keeps the display order independent of returned choices" do
    names = Theme.available
    names.clear
    Theme.available.first(2).should eq(["goridark", "goriday"])
  end
end

describe Theme do
  it "falls back without altering the active theme" do
    saved = Theme.active_name
    Theme.canonical("missing theme").should eq(Theme::DEFAULT_THEME)
    Theme.active_name.should eq(saved)
  end
end

describe Theme do
  it "does not invalidate caches on repeated fallback" do
    saved = Theme.active_name
    Theme.apply(Theme::DEFAULT_THEME)
    revision = Theme.revision
    Theme.apply("missing theme").should be_false
    Theme.revision.should eq(revision)
  ensure
    Theme.apply(saved) if saved
  end
end

describe Theme do
  it "sorts visible theme files and preserves first valid names" do
    previous = ENV["GORI_HOME"]
    saved = Theme.active_name
    ENV["GORI_HOME"] = File.tempname("palette")
    dir = Gori::Paths.themes_dir
    Dir.mkdir_p(dir)
    %w[z-last.json .hidden.json not.txt A-first.json a-first.json].each do |file|
      File.write(File.join(dir, file), file == "A-first.json" ? %({"base":"goriday"}) : "{}")
    end
    Theme.load_custom
    Theme.available[Theme::BUILTIN_THEMES.size..].should eq(["a-first", "z-last"])
    Theme.palette("a-first").should eq(Theme::GORIDAY)
  ensure
    if previous
      ENV["GORI_HOME"] = previous
      FileUtils.rm_rf(dir) if dir
      Theme.load_custom
      Theme.apply(saved) if saved
    end
  end
end
