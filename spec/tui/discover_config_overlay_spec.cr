require "../spec_helper"
require "../support/memory_backend"
require "../support/overlay_harness"

include Gori::Tui

private def dseed : DiscoverSeed
  DiscoverSeed.new([{"/", "http://h.test/"}], "h.test")
end

describe Gori::Tui::DiscoverConfigOverlay do
  it "carries custom headers into the built config" do
    ov = DiscoverConfigOverlay.new(dseed)
    ov.set_headers([{"Authorization", "Bearer t"}, {"X-Env", "staging"}])
    ov.headers.should eq([{"Authorization", "Bearer t"}, {"X-Env", "staging"}])
    ov.build_config.headers.should eq([{"Authorization", "Bearer t"}, {"X-Env", "staging"}])
  end

  it "defaults to no custom headers" do
    DiscoverConfigOverlay.new(dseed).build_config.headers.should be_empty
  end

  it "exposes a headers row before the start row" do
    ov = DiscoverConfigOverlay.new(dseed)
    (DiscoverConfigOverlay::ROW_HEADERS < DiscoverConfigOverlay::ROW_START).should be_true
    ov.set_selected(DiscoverConfigOverlay::ROW_HEADERS)
    ov.on_headers_row?.should be_true
    ov.on_start_row?.should be_false
  end

  it "renders without crashing and maps a click to the headers row" do
    ov = DiscoverConfigOverlay.new(dseed)
    ov.set_headers([{"A", "b"}])
    screen = Screen.new(MemoryBackend.new(80, 24))
    area = Rect.new(0, 0, 80, 24)
    ov.render(screen, area)
    box = ov.overlay_box(area).not_nil!
    ov.row_at(box, box.x + 3, box.y + 3 + DiscoverConfigOverlay::ROW_HEADERS)
      .should eq(DiscoverConfigOverlay::ROW_HEADERS)
  end

  # --- Overlay seam (see overlay.cr): the routing the Runner's generic dispatch replaced.
  # OverlayHarness replays Runner#dispatch_overlay_key / #dispatch_overlay_click.
  it "exposes the chrome the collapsed ladders used to hard-code" do
    OverlayHarness.new(DiscoverConfigOverlay.new(dseed)).assert_chrome(OverlayKind::DiscoverConfig, "DISCOVER")
  end

  it "↵ on Start commits; esc cancels without starting a run" do
    ov = DiscoverConfigOverlay.new(dseed)
    h = OverlayHarness.new(ov)
    ov.set_selected(DiscoverConfigOverlay::ROW_START)
    h.press(Termisu::Input::Key::Enter).should eq(:closed)
    h.commits.should eq(1)

    esc = OverlayHarness.new(DiscoverConfigOverlay.new(dseed))
    esc.press(Termisu::Input::Key::Escape).should eq(:closed)
    esc.commits.should eq(0)
  end

  it "keeps the popup up when the closure refuses (neither spider nor bruteforce)" do
    ov = DiscoverConfigOverlay.new(dseed)
    h = OverlayHarness.new(ov, commit: false)
    ov.set_selected(DiscoverConfigOverlay::ROW_START)
    h.press(Termisu::Input::Key::Enter).should eq(:open)
    h.commits.should eq(1) # it DID run — it just refused to close
  end

  it "↵ starts from any row without flipping it; ␣ on Start starts too (#1373)" do
    ov = DiscoverConfigOverlay.new(dseed)
    h = OverlayHarness.new(ov)
    ov.set_selected(DiscoverConfigOverlay::ROW_SPIDER)
    before = ov.build_config.spider?
    h.press(Termisu::Input::Key::Enter).should eq(:closed)
    h.commits.should eq(1)
    ov.build_config.spider?.should eq(before)

    sp = DiscoverConfigOverlay.new(dseed)
    hs = OverlayHarness.new(sp)
    sp.set_selected(DiscoverConfigOverlay::ROW_START)
    hs.press(Termisu::Input::Key::Space).should eq(:closed)
    hs.commits.should eq(1)
  end

  it "draws the start-at row as the selected path, clipped to the card (#1373)" do
    long = "/#{"x" * 60}/"
    ov = DiscoverConfigOverlay.new(DiscoverSeed.new(
      [{long, "http://127.0.0.1:19011#{long}"}, {"/login/", "http://127.0.0.1:19011/login/"}], "127.0.0.1:19011"))
    h = OverlayHarness.new(ov)
    box = h.box.not_nil!
    y = box.y + 3 + DiscoverConfigOverlay::ROW_TARGET
    row = h.render.row(y)
    row.should_not contain(%({"))
    row.should contain("xxxx")
    # The border cell survives: the value is clipped, not drawn over the card edge.
    row[box.right - 1].should eq('│')
    h.press(Termisu::Input::Key::Right).should eq(:open)
    ov.selected_target.should eq("http://127.0.0.1:19011/login/")
    row = h.render.row(y)
    row.should contain("/login/")
    row.should_not contain("xxxx")
  end

  it "↵ on the headers row raises the sub-editor instead of committing or closing" do
    ov = DiscoverConfigOverlay.new(dseed)
    opened = 0
    ov.on_edit_headers = -> { opened += 1; nil }
    h = OverlayHarness.new(ov)
    ov.set_selected(DiscoverConfigOverlay::ROW_HEADERS)
    h.press(Termisu::Input::Key::Enter).should eq(:open)
    opened.should eq(1)
    h.commits.should eq(0)
  end

  it "␣ on a checkbox row toggles it and stays open" do
    ov = DiscoverConfigOverlay.new(dseed)
    h = OverlayHarness.new(ov)
    ov.set_selected(DiscoverConfigOverlay::ROW_SPIDER)
    before = ov.build_config.spider?
    h.press(Termisu::Input::Key::Space).should eq(:open)
    ov.build_config.spider?.should eq(!before)
    h.commits.should eq(0)
  end

  it "␣ on the keep-alive row turns connection reuse off in the built config" do
    # On by default — a run's largest cost against a remote origin is the handshake per probe
    # — but the row exists because a target with per-connection behaviour needs it off.
    ov = DiscoverConfigOverlay.new(dseed)
    ov.build_config.keep_alive?.should be_true
    h = OverlayHarness.new(ov)
    ov.set_selected(DiscoverConfigOverlay::ROW_KEEP)
    h.press(Termisu::Input::Key::Space).should eq(:open)
    ov.build_config.keep_alive?.should be_false
    h.commits.should eq(0)
  end

  it "←/→ cycles the row under the cursor" do
    ov = DiscoverConfigOverlay.new(dseed)
    h = OverlayHarness.new(ov)
    ov.set_selected(DiscoverConfigOverlay::ROW_DEPTH)
    depth = ov.build_config.max_depth
    h.press(Termisu::Input::Key::Right).should eq(:open)
    ov.build_config.max_depth.should_not eq(depth)
  end

  it "a click routes rows exactly like ␣; a click outside dismisses" do
    ov = DiscoverConfigOverlay.new(dseed)
    opened = 0
    ov.on_edit_headers = -> { opened += 1; nil }
    h = OverlayHarness.new(ov)
    # Rows start at box.y + 3 (see render).
    h.click_in_box(3, 3 + DiscoverConfigOverlay::ROW_HEADERS).should eq(:open)
    opened.should eq(1)
    h.click_in_box(3, 3 + DiscoverConfigOverlay::ROW_START).should eq(:closed)
    h.commits.should eq(1)

    away = OverlayHarness.new(DiscoverConfigOverlay.new(dseed))
    away.click(0, 0).should eq(:closed)
    away.commits.should eq(0)
  end

  it "the wheel moves the selected row (base handle_wheel delegates to move)" do
    ov = DiscoverConfigOverlay.new(dseed)
    OverlayHarness.new(ov).wheel(DiscoverConfigOverlay::ROW_START)
    ov.on_start_row?.should be_true
  end

  it "dismisses (never starts a run on) a click when the window is too small" do
    # The overlay_box → nil path. OverlayHarness::DEFAULT_AREA is the whole screen, so this
    # path is unreachable through the default — pass an area that actually forces it. A
    # discovery run fires real traffic, so an unrenderable card MUST cancel, matching the
    # pre-seam `return close_discover_config if box.nil?`.
    tiny = Gori::Tui::Rect.new(0, 0, 29, 6)
    ov = DiscoverConfigOverlay.new(dseed)
    ov.overlay_box(tiny).should be_nil
    ov.handle_click(tiny, 5, 3).should eq(:cancel)
    h = OverlayHarness.new(ov, area: tiny)
    h.click(5, 3).should eq(:closed)
    h.commits.should eq(0)
    h.rendered?("config needs").should be_true
  end

  it "still hit-tests its rows in the rect the shell actually passes (layout.body)" do
    # Production hands an overlay `layout.body` — 6 rows shorter and offset from the screen,
    # which for this card is where it starts getting clipped.
    body = Gori::Tui::Rect.new(2, 4, 76, 18)
    ov = DiscoverConfigOverlay.new(dseed)
    h = OverlayHarness.new(ov, area: body)
    box = h.box.not_nil!
    ov.row_at(box, box.x + 3, box.y + 3 + DiscoverConfigOverlay::ROW_START)
      .should eq(DiscoverConfigOverlay::ROW_START)
    h.click_in_box(3, 3 + DiscoverConfigOverlay::ROW_START).should eq(:closed)
    h.commits.should eq(1)
  end
end

describe "Gori::Tui::DiscoverSeed.build" do
  it "starts a file path at its directory, not at the file with a slash appended" do
    o = "http://h.test"
    DiscoverSeed.build(o, ["/app/index.html?x=1"]).choices.should eq([{"/app/", "#{o}/app/"}, {"/", "#{o}/"}])
    DiscoverSeed.build(o, ["/index.html"]).choices.should eq([{"/", "#{o}/"}])
    DiscoverSeed.build("http://h.test:8080", ["/"]).base_label.should eq("h.test:8080") # the port tells two services apart
    DiscoverSeed.build(o, ["/notes", "/notes/"]).choices.should eq([{"/notes/", "#{o}/notes/"}, {"/", "#{o}/"}])
  end

  # `Discover::Plan` expands its seed, and this one is a URL somebody else wrote.
  it "spells token text in a captured URL so the plan keeps it" do
    with_env_syntax(Gori::Env::Syntax::Namespaced) do
      seed = DiscoverSeed.build("http://$ENV.KEY.evil.test", ["/$ENV.KEY/a", "/odata/$metadata"])
      seed.choices.map(&.[1]).each { |url| Gori::Env.token_names(url).should be_empty }
      seed.choices.map(&.[0]).should eq(["/$ENV.KEY/a/", "/odata/$metadata/", "/"])
      parts = Gori::Discover::Url.parse(Gori::Env.expand(seed.choices[0][1])).not_nil!
      parts.host.should eq("$env.key.evil.test")
      DiscoverSeed.build("http://a.test", ["/odata/$metadata"]).choices[0][1].should eq("http://a.test/odata/$metadata/")
    end
  end

  # Any dot used to read as a file, so a dotted DIRECTORY lost its own subtree and the default
  # start target became its parent: a wider crawl than the endpoint the operator picked.
  it "keeps a dotted directory segment as a directory" do
    DiscoverSeed.start_dir("/api/v1.2").should eq("/api/v1.2/")
    DiscoverSeed.start_dir("/.well-known").should eq("/.well-known/")
    DiscoverSeed.start_dir("/static/jquery.min.js").should eq("/static/")
    DiscoverSeed.start_dir("/media/clip.mp4").should eq("/media/")
  end
end

describe "Discover config on short terminals" do
  it "keeps the selected row visible and hit-tests the scrolled window" do
    [18, 20, 24].each do |height|
      ov = DiscoverConfigOverlay.new(dseed)
      area = Layout.compute(80, height).body
      h = OverlayHarness.new(ov, area: area)
      ov.set_selected(DiscoverConfigOverlay::ROW_HEADERS)
      mb = h.render
      mb.contains?("custom headers:").should be_true
      box = h.box.not_nil!
      row = (box.y...box.bottom).find { |y| mb.row(y).includes?("custom headers:") }.not_nil!
      ov.row_at(box, box.x + 3, row).should eq(DiscoverConfigOverlay::ROW_HEADERS)
      ov.row_at(box, box.x + 3, box.bottom - 1).should be_nil
      ov.set_selected(DiscoverConfigOverlay::ROW_START)
      h.render.contains?("Start discovery").should be_true
      ov.set_selected(0)
      h.render.contains?("start at:").should be_true
    end
  end

  it "does not launch or open a child after a resize hides the card" do
    ov = DiscoverConfigOverlay.new(dseed)
    ov.render(Screen.new(MemoryBackend.new(80, 24)), Layout.compute(80, 24).body)
    ov.render(Screen.new(MemoryBackend.new(80, 12)), Layout.compute(80, 12).body)
    ov.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Enter)).should eq(:stay)
    opened = false
    ov.on_edit_headers = -> { opened = true; nil }
    ov.set_selected(DiscoverConfigOverlay::ROW_HEADERS)
    ov.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Enter)).should eq(:stay)
    opened.should be_false
    ov.set_selected(DiscoverConfigOverlay::ROW_START)
    ov.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Space)).should eq(:stay)
    ov.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Escape)).should eq(:cancel)
    ov.render(Screen.new(MemoryBackend.new(80, 24)), Layout.compute(80, 24).body)
    ov.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Enter)).should eq(:commit)
  end
end

describe "Gori::Tui::DiscoverConfigOverlay on a typed URL" do
  it "types the start URL into its first row, ␣ and ←/→ included, and starts from it" do
    ov = DiscoverConfigOverlay.new(DiscoverSeed.typed)
    h = OverlayHarness.new(ov)
    ov.commit_blocker.should_not be_nil
    h.type("127.0.0.1:19501/ a")
    h.press(Termisu::Input::Key::Left)
    h.press(Termisu::Input::Key::Backspace)
    ov.selected_target.should eq("127.0.0.1:19501/a")
    ov.commit_blocker.should be_nil
    ov.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Enter)).should eq(:commit)
  end

  it "leaves the field on ↓ and does not cycle a target list it does not have" do
    ov = DiscoverConfigOverlay.new(DiscoverSeed.typed)
    h = OverlayHarness.new(ov)
    h.press(Termisu::Input::Key::Down)
    h.type("x")
    ov.selected_target.should eq("")
    ov.set_selected(DiscoverConfigOverlay::ROW_TARGET)
    ov.toggle
    ov.selected_target.should eq("")
  end
end
