require "../support/settings"

describe Gori::Settings, ".import_diff" do
  it "applies the real section parser without changing the settings or writing a file" do
    previous = Gori::Settings.path_override
    path = File.tempname("gori-compare")
    Gori::Settings.path_override = path
    saved = Gori::Settings.export_document(Gori::Settings::SECTION_KEYS)
    port = Gori::Settings.bind_port
    raw = %({"network":{"bind_port":#{port}},"display":{"preview_body_kib":-42},"theme":"goriday","unknown":null})
    diff = Gori::Settings.import_diff(JSON.parse(raw), ["network", "display", "unknown"]).changes
    diff.keys.should eq(["network", "display"])
    diff["network"].should be_empty
    diff["display"].should eq(["display.preview_body_kib  #{Gori::Settings.preview_body_kib} → 1"])
    Gori::Settings.export_document(Gori::Settings::SECTION_KEYS).should eq(saved)
    File.exists?(path).should be_false
  ensure
    Gori::Settings.path_override = previous
  end

  it "shows both directions of the redaction default even when false is omitted" do
    previous = Gori::Settings.redaction_default?
    [true, false].each do |target|
      Gori::Settings.redaction_default = !target
      root = JSON.parse(%({"redaction":{"default":#{target}}}))
      diff = Gori::Settings.import_diff(root).changes
      diff["redaction"].should eq(["redaction.default  #{!target} → #{target}"])
      Gori::Settings.redaction_default?.should eq(!target)
    end
  ensure
    Gori::Settings.redaction_default = previous unless previous.nil?
  end

  it "shows built-in theme names but hides custom names and command text" do
    old = Gori::Settings.theme
    Gori::Settings.theme = "goridark"
    themes = ["goridark", "goriday"]
    root = JSON.parse(%({"theme":"goriday","editor":{"command":"private"}}))
    diff = Gori::Settings.import_diff(root, builtin_themes: themes).changes
    diff["theme"].should eq(["theme  goridark → goriday"])
    diff["editor"].should eq(["editor.command  changed (values hidden)"])
    hidden = Gori::Settings.import_diff(JSON.parse(%({"theme":"private"})), builtin_themes: themes).changes
    hidden["theme"].should eq(["theme  changed (values hidden)"])
    Gori::Settings.theme.should eq("goridark")
  ensure
    Gori::Settings.theme = old if old
  end

  it "counts list clears and replacements without disclosing keys, entries or ignored local settings" do
    tabs = Gori::Settings.tab_prefs
    env = Gori::Settings.env_vars
    Gori::Settings.tab_prefs = [{"old", true}]
    Gori::Settings.env_vars = [{"SECRET", "before"}]
    root = JSON.parse(%({"tabs":[],"env":{"prefix":"!","vars":[{"key":"OTHER","value":"private"}]}}))
    diff = Gori::Settings.import_diff(root).changes
    diff["tabs"].should eq(["tabs  replace list (1 → 0)"])
    diff["env"].should eq(["env.vars  replace list (1 → 1)"])
    Gori::Settings.env_vars.should eq([{"SECRET", "before"}])
    Gori::Settings.tab_prefs.should eq([{"old", true}])
  ensure
    Gori::Settings.tab_prefs = tabs if tabs
    Gori::Settings.env_vars = env if env
  end

  it "keeps rejected values out of warnings, and restores state after a refusal" do
    previous = Gori::Settings.warning_io
    warnings = IO::Memory.new
    Gori::Settings.warning_io = warnings
    diff = Gori::Settings.import_diff(JSON.parse(%({"user_agents":"private"})))
    diff.warning.should be_true
    warnings.to_s.should be_empty
    expect_raises(Gori::Error) do
      Gori::Settings.import_diff(JSON.parse(%({"network":{"upstream_proxy":123}})))
    end
    Gori::Settings.warning_io.should be(warnings)
  ensure
    Gori::Settings.warning_io = previous
  end
end

describe Gori::Settings, "wallpaper profiles" do
  it "restricts stem punctuation to the tail and keeps device names reserved" do
    %w[0 a x__- z-1 com10 lpt1-2].each { |name| Gori::Settings.valid_wallpaper_name?(name).should be_true }
    ["_x", "-0", "z\xFF", "a\0", "aA", "e\u0301", "prn", "aux", "com0", "lpt9"].each do |name|
      Gori::Settings.valid_wallpaper_name?(name).should be_false
    end
  end

  it "accepts all built-in scenes in display profiles" do
    previous = Gori::Settings.picker_wallpaper
    Gori::Settings.picker_wallpaper = "stars"
    Gori::Settings::PICKER_SCENES.each_key do |name|
      profile = JSON.parse(%({"display":{"picker_wallpaper":"#{name}"}}))
      Gori::Settings.import_diff(profile).changes["display"].should contain("display.picker_wallpaper  stars → #{name}")
    end
  ensure
    Gori::Settings.picker_wallpaper = previous if previous
  end

  it "keeps built-in diffs readable and hides custom names in both directions" do
    previous = Gori::Settings.picker_wallpaper
    Gori::Settings.picker_wallpaper = "stars"
    gold = JSON.parse(%({"display":{"picker_wallpaper":"gold"}}))
    custom = JSON.parse(%({"display":{"picker_wallpaper":"custom:secret"}}))
    field = "display.picker_wallpaper"
    Gori::Settings.import_diff(gold).changes["display"].should contain("#{field}  stars → gold")
    Gori::Settings.import_diff(custom).changes["display"].should contain("#{field}  changed (values hidden)")
    Gori::Settings.picker_wallpaper = "custom:secret"
    Gori::Settings.import_diff(gold).changes["display"].should contain("#{field}  changed (values hidden)")
    profile = JSON.parse(Gori::Settings.export_document(["display"]))
    profile["display"]["picker_wallpaper"].should eq("custom:secret")
    Gori::Settings.import_diff(profile).changes["display"].should be_empty
  ensure
    Gori::Settings.picker_wallpaper = previous if previous
  end

  it "accepts only portable stems and treats bad profile values as stars" do
    previous = Gori::Settings.picker_wallpaper
    Gori::Settings.picker_wallpaper = "gold"
    ["", ".", "..", "/bad", "foo.txt", "a\\b", "a/b", "A", "x\n", "한", "con", "com1", "nul", "lpt0", "-dash", "_foo", "x" * 65].each do |name|
      raw = {"display" => {"picker_wallpaper" => "custom:#{name}"}}.to_json
      rows = Gori::Settings.import_diff(JSON.parse(raw)).changes["display"]
      rows.should contain("display.picker_wallpaper  gold → stars")
    end
    Gori::Settings.valid_wallpaper_name?("1_-" + "a" * 61).should be_true
    Gori::Settings.valid_wallpaper_name?("\xFF").should be_false
  ensure
    Gori::Settings.picker_wallpaper = previous if previous
  end
end
