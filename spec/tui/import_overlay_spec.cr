require "../spec_helper"
require "../support/memory_backend"
require "../support/overlay_harness"
require "../support/tui_probes"

include Gori::Tui

private def key(k : Termisu::Input::Key, char : Char? = nil) : Termisu::Event::Key
  Termisu::Event::Key.new(k, Termisu::Input::Modifier::None, char)
end

private def type(ov : ImportOverlay, text : String) : Nil
  text.each_char { |c| ov.handle_key(key(Termisu::Input::Key::Unknown, c)) }
end

describe Gori::Tui::ImportOverlay do
  it "titles and describes the card by import kind" do
    {:har => "HAR", :project_archive => "project archive", :urls => "URLs", :oas => "OpenAPI",
     :postman => "Postman", :insomnia => "Insomnia", :burp => "Burp",
     :wsdl => "WSDL", :graphql => "GraphQL"}.each do |kind, want|
      ov = ImportOverlay.new(kind)
      ov.label.should eq(want)
      backend = MemoryBackend.new(100, 30)
      ov.render(Screen.new(backend), Rect.new(0, 0, 100, 30))
      backend.contains?("IMPORT #{want.upcase}").should be_true
    end
  end

  it "gives every import kind its own blurb, drawn in full inside the card" do
    # Two failures at once: the generic "Load flows into History." is the else-branch
    # fallback (a kind added to the parser table but never described here), and a blurb
    # longer than the 76-wide card's text column would be silently clipped by `width:`.
    {:har             => "browser or proxy HAR export",
     :project_archive => "add it to this machine's project list.",
     :urls            => "one URL per line",
     :oas             => "OpenAPI spec",
     :postman         => "Build request templates from a Postman Collection v2 export.",
     :insomnia        => "Build request templates from an Insomnia v4 JSON export.",
     :burp            => "Load saved Burp items into History — request and response, byte-exact.",
     :wsdl            => "Build request templates from a WSDL 1.1 service — one per operation.",
     :graphql         => "Build query/mutation templates from introspection JSON; sends nothing.",
    }.each do |kind, fragment|
      backend = MemoryBackend.new(100, 30)
      ImportOverlay.new(kind).render(Screen.new(backend), Rect.new(0, 0, 100, 30))
      backend.contains?(fragment).should be_true
      backend.contains?("Load flows into History.").should be_false
    end
    # Every registered kind is described — no source can be added without a blurb. `:curl` is
    # the one kind this card never opens for: a curl command is pasted, not saved, so
    # Import: cURL opens `CurlPasteOverlay` instead (#1244).
    (Gori::Import::LABELS.keys - [:curl]).size.should eq(8)
    archive_backend = MemoryBackend.new(100, 30)
    ImportOverlay.new(:project_archive).render(Screen.new(archive_backend), Rect.new(0, 0, 100, 30))
    archive_backend.contains?("add it to this machine's project list.").should be_true
  end

  it "centers the card in the body area" do
    ov = ImportOverlay.new(:har)
    area = Rect.new(0, 0, 100, 30)
    box = ov.overlay_box(area).not_nil!
    # Equal slack either side (within a cell, for odd remainders) — i.e. actually centered,
    # not merely inset. This is the whole point of the change: it used to be a status row.
    (box.x - area.x).should eq(area.right - box.right)
    (box.y - area.y).should eq(area.bottom - box.bottom)
    box.y.should be > area.y # NOT anchored to an edge
  end

  it "declines to draw a phantom box when the window is too small" do
    ov = ImportOverlay.new(:har)
    ov.overlay_box(Rect.new(0, 0, 30, 30)).should be_nil # too narrow
    ov.overlay_box(Rect.new(0, 0, 100, 8)).should be_nil # too short
    ov.overlay_box(Rect.new(0, 0, 0, 0)).should be_nil
  end

  it "collects a typed path and submits it on enter" do
    ov = ImportOverlay.new(:har)
    type(ov, "/tmp/x.har")
    ov.path.should eq("/tmp/x.har")
    ov.handle_key(key(Termisu::Input::Key::Enter)).should eq(:commit)
  end

  it "submits the absolute path of a file completed from the wordlists directory" do
    with_wordlist_home do |directory|
      Dir.mkdir_p(directory)
      source = File.join(directory, "captured-session.har")
      File.write(source, "{}")
      overlay = ImportOverlay.new(:har)
      harness = OverlayHarness.new(overlay)

      harness.type("captured-session")
      harness.press(Termisu::Input::Key::Enter).should eq(:closed)
      overlay.path.should eq(source)
    end
  end

  it "collects a GraphQL path and endpoint before committing through the shell" do
    ov = ImportOverlay.new(:graphql)
    h = OverlayHarness.new(ov)
    submitted = [] of {String, String?}
    h.on_commit do
      submitted << {ov.path, ov.endpoint}
      true
    end
    h.type("/no/such/gori-graphql-schema.json")
    h.press(Termisu::Input::Key::Enter).should eq(:open)
    h.rendered?("endpoint URL").should be_true
    h.type("https://api.test/graphql")
    h.press(Termisu::Input::Key::Enter).should eq(:closed)
    submitted.should eq([{"/no/such/gori-graphql-schema.json", "https://api.test/graphql"}])
  end

  it "cancels on esc" do
    ov = ImportOverlay.new(:har)
    ov.handle_key(key(Termisu::Input::Key::Escape)).should eq(:cancel)
  end

  it "backs out of the endpoint step with the path intact before cancelling" do
    ov = ImportOverlay.new(:graphql)
    h = OverlayHarness.new(ov)
    h.type("/no/such/schema.json")
    ov.footer_text.should contain("Esc:Cancel")
    h.press(Termisu::Input::Key::Enter)
    ov.footer_text.should contain("Esc:Back")
    h.type("https://api.test/graphql")
    h.press(Termisu::Input::Key::Escape).should eq(:open)
    h.rendered?("source path").should be_true
    ov.path.should eq("/no/such/schema.json")
    h.press(Termisu::Input::Key::Enter).should eq(:open)
    ov.endpoint.should eq("https://api.test/graphql")
    h.press(Termisu::Input::Key::Escape).should eq(:open)
    h.press(Termisu::Input::Key::Escape).should eq(:closed)
    h.commits.should eq(0)
  end

  it "keeps an empty or whitespace-only endpoint open without committing" do
    ov = ImportOverlay.new(:graphql)
    h = OverlayHarness.new(ov)
    h.type("/no/such/schema.json")
    h.press(Termisu::Input::Key::Enter)
    h.press(Termisu::Input::Key::Enter).should eq(:open)
    h.type("  ")
    h.press(Termisu::Input::Key::Enter).should eq(:open)
    h.rendered?("endpoint URL").should be_true
    ov.path.should eq("/no/such/schema.json")
    h.commits.should eq(0)
  end

  it "routes a bracketed paste and IME preedit to the endpoint field" do
    ov = ImportOverlay.new(:graphql)
    h = OverlayHarness.new(ov)
    h.type("/no/such/schema.json")
    h.press(Termisu::Input::Key::Enter)
    paste = PasteNewline.new
    paste.swallow?(key(Termisu::Input::Key::PasteStart)).should be_true
    "https://api.test/graphql".each_char do |c|
      ev = key(Termisu::Input::Key::Unknown, c)
      paste.swallow?(ev).should be_false
      ov.takes_pasted?(ev).should be_true
      ov.handle_key(ev).should eq(:stay)
    end
    ov.takes_pasted?(key(Termisu::Input::Key::Enter)).should be_false
    paste.swallow?(key(Termisu::Input::Key::PasteEnd)).should be_true
    ov.endpoint.should eq("https://api.test/graphql")
    h.preedit("preedithere")
    h.rendered?("preedithere").should be_true
    h.press(Termisu::Input::Key::Escape)
    h.rendered?("preedithere").should be_false
    ov.path.should eq("/no/such/schema.json")
    h.commits.should eq(0)
  end

  it "keeps path completion closed while editing the endpoint" do
    file = File.tempfile("gori-import", ".json")
    file.close
    begin
      ov = ImportOverlay.new(:graphql)
      h = OverlayHarness.new(ov)
      h.type(file.path)
      h.press(Termisu::Input::Key::Enter)
      h.type("https://api.test/graphql")
      {Termisu::Input::Key::Up, Termisu::Input::Key::Down,
       Termisu::Input::Key::Tab, Termisu::Input::Key::BackTab}.each do |k|
        h.press(k).should eq(:open)
      end
      h.wheel(3)
      h.rendered?(File.basename(file.path)).should be_false
      ov.endpoint.should eq("https://api.test/graphql")
      ov.path.should eq(file.path)
      h.press(Termisu::Input::Key::Escape).should eq(:open)
      h.rendered?("source path").should be_true
      ov.path.should eq(file.path)
    ensure
      file.delete
    end
  end

  it "places the caret in the field shown on each step" do
    ov = ImportOverlay.new(:graphql)
    h = OverlayHarness.new(ov)
    h.type("/no/such/schema.json")
    h.render
    h.click_in_box(10, 3).should eq(:open)
    h.type("X")
    ov.path.should eq("X/no/such/schema.json")
    h.press(Termisu::Input::Key::Enter)
    h.type("https://api.test/graphql")
    h.render
    h.click_in_box(18, 3).should eq(:open)
    h.type("X")
    ov.endpoint.should eq("https://Xapi.test/graphql")
    ov.path.should eq("X/no/such/schema.json")
  end

  it "renders the typed path inside the card" do
    ov = ImportOverlay.new(:urls)
    type(ov, "/tmp/urls.txt")
    backend = MemoryBackend.new(100, 30)
    ov.render(Screen.new(backend), Rect.new(0, 0, 100, 30))
    backend.contains?("/tmp/urls.txt").should be_true
    backend.contains?("Path").should be_true
  end

  it "matches the next Enter and Esc while navigating path completions" do
    dir = File.tempname("gori-folder-choices")
    begin
      Dir.mkdir_p(File.join(dir, "demo"))
      File.write(File.join(dir, "demo", "sample.txt"), "")
      ov = ImportOverlay.new(:urls)
      footer = -> {
        backend = MemoryBackend.new(100, 1)
        Overlay.footer(ov).as(HintRow).draw(Screen.new(backend), 0, 0, 100)
        backend.row(0).strip
      }
      footer.call.should contain("Esc:Cancel")
      type(ov, "#{dir}/")
      footer.call.should contain("Enter:Open folder")
      ov.handle_key(key(Termisu::Input::Key::Enter)).should eq(:stay)
      footer.call.should contain("Tab:Pick  Enter:Import  Esc:Close")
      ov.handle_key(key(Termisu::Input::Key::Escape)).should eq(:stay)
      footer.call.should_not contain("Tab:Pick")
      footer.call.should contain("Esc:Cancel")
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "leaves the caret at the end of a tab-completed path, so typing continues after it" do
    # REGRESSION: the completion applied but the caret stayed where it was, mid-path, so
    # the next keystroke landed inside the filename. Driven end-to-end through handle_key
    # (not just TextField#set) so the whole accept path stays covered.
    dir = File.join(Dir.tempdir, "gori-import-spec-#{Process.pid}")
    Dir.mkdir_p(dir)
    File.write(File.join(dir, "sample.har"), "{}")
    begin
      ov = ImportOverlay.new(:har)
      type(ov, "#{dir}/")                          # opens the dropdown on sample.har
      ov.handle_key(key(Termisu::Input::Key::Tab)) # accept the completion
      ov.path.should eq("#{dir}/sample.har")       # applied after the prefix as typed…
      type(ov, "X")                                # …and the caret is at the END
      ov.path.should eq("#{dir}/sample.harX")      # not "sample.Xhar" or similar
    ensure
      FileUtils.rm_rf(dir)
    end
  end

  it "consumes clicks inside the card but dismisses on a click-away" do
    # Inherited from Overlay's default handle_click — there is one field and it always
    # holds focus, so a click inside has nothing to select but must not read as a dismiss.
    ov = ImportOverlay.new(:har)
    area = Rect.new(0, 0, 100, 30)
    box = ov.overlay_box(area).not_nil!
    ov.handle_click(area, box.x + 2, box.y + 3).should eq(:stay)
    ov.handle_click(area, box.x - 1, box.y).should eq(:cancel)
  end
end

# The seam the migration bought: the Runner no longer owns a handle_import_key, a
# click_import, an @import_overlay ivar or the "IMPORT #{label}" title interpolation —
# it opens this overlay with an on_commit closure and dispatches generically.
describe "Gori::Tui::ImportOverlay — Overlay seam" do
  it "names itself in the focus badge by SOURCE FORMAT, not just \"IMPORT\"" do
    # This was a Runner-side `"IMPORT #{@import_overlay.try(&.label) || "FILE"}"`; the
    # per-kind title has to survive the move, or every import reads the same in the badge.
    {:har => "IMPORT HAR", :urls => "IMPORT URLs", :oas => "IMPORT OpenAPI"}.each do |kind, want|
      OverlayHarness.new(ImportOverlay.new(kind)).assert_chrome(OverlayKind::Import, want)
    end
  end

  it "drives type → ↵ → on_commit → close through the generic shell dispatch" do
    ov = ImportOverlay.new(:har)
    h = OverlayHarness.new(ov)
    imported = [] of {Symbol, String}
    h.on_commit do
      imported << {ov.kind, ov.path} # the open-site reads kind/path off the form
      true
    end

    h.type("/tmp/x.har").should eq(:open)
    h.press(Termisu::Input::Key::Enter).should eq(:closed)
    imported.should eq([{:har, "/tmp/x.har"}])
  end

  it "esc cancels without importing, and a click-away is a dismiss (never an import)" do
    h = OverlayHarness.new(ImportOverlay.new(:har))
    h.press(Termisu::Input::Key::Escape).should eq(:closed)
    h.commits.should eq(0)

    away = OverlayHarness.new(ImportOverlay.new(:har))
    away.click(0, 0).should eq(:closed)
    away.commits.should eq(0)
  end

  it "routes IME preedit to the path field" do
    h = OverlayHarness.new(ImportOverlay.new(:har))
    h.preedit("preedithere")
    h.rendered?("preedithere").should be_true
  end
end

describe "ImportOverlay hint on an 80-column row" do
  it "keeps the key that imports, under the longest title" do
    ov = ImportOverlay.new(:project_archive)
    Chrome.status_row(Overlay.footer(ov), ov.title).should match(/(?:Enter|↵):Import/)
  end
end
