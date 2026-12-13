require "../spec_helper"
require "../support/memory_backend"
require "../support/overlay_harness"
require "../support/tui_probes"

include Gori::Tui

# The curl paste box (#1244). The routing — a Repeater sub-tab or History — is the injected
# on_commit closure at the open-site (`Runner#open_curl_paste`); these pin what the card owns:
# when ↵ commits and when it is a newline, and the one-line preview of what a commit would do.
describe Gori::Tui::CurlPasteOverlay do
  it "exposes its chrome, one kind for both destinations" do
    OverlayHarness.new(CurlPasteOverlay.new(:repeater)).assert_chrome(OverlayKind::CurlPaste, "PASTE cURL")
    OverlayHarness.new(CurlPasteOverlay.new(:history)).assert_chrome(OverlayKind::CurlPaste, "IMPORT cURL")
  end

  it "refreshes Enter after edits and bracketed paste changes between repaints" do
    ov = CurlPasteOverlay.new(:history)
    render = -> {
      backend = MemoryBackend.new(80, 1)
      ov.shortcut_hints.draw(Screen.new(backend), 0, 0, 80)
      backend.row(0)
    }
    ov.paste_text("curl 'https://example.test/")
    2.times { render.call.should contain("Enter:Continue") }
    ov.preview[1].should be_false
    ov.paste_text("'")
    ov.preview[1].should be_true
    render.call.should contain("Enter:Import")
    ov.pasting = -> { true }
    render.call.should contain("Enter:Continue")
    ov.pasting = -> { false }
    render.call.should contain("Enter:Import")
  end

  it "commits a complete command on ↵" do
    ov = CurlPasteOverlay.new(:repeater)
    h = OverlayHarness.new(ov)
    h.type("curl https://acme.test/p")
    h.press(Termisu::Input::Key::Enter).should eq(:closed)
    h.commits.should eq(1)
    ov.text.should eq("curl https://acme.test/p")
  end

  # A shell's PS2 rule: a trailing `\` or an open quote means "not finished yet".
  it "continues an incomplete command on ↵ instead of committing it" do
    ov = CurlPasteOverlay.new(:repeater)
    h = OverlayHarness.new(ov)
    h.type("curl 'https://acme.test/p' \\")
    h.press(Termisu::Input::Key::Enter).should eq(:open)
    h.type("  -H 'A: 1")
    h.press(Termisu::Input::Key::Enter).should eq(:open)
    h.type("'")
    h.commits.should eq(0)
    h.press(Termisu::Input::Key::Enter).should eq(:closed)
    h.commits.should eq(1)
    ov.text.should eq("curl 'https://acme.test/p' \\\n  -H 'A: 1\n'")
  end

  # Chrome's "Copy all as cURL" ends each command in ` ;⏎`: a ↵ that committed mid-paste would
  # scatter the rest of the clipboard into whatever the shell restored.
  it "takes every line break of a bracketed paste as a newline" do
    ov = CurlPasteOverlay.new(:history)
    ov.pasting = -> { true }
    h = OverlayHarness.new(ov)
    ov.takes_pasted?(Termisu::Event::Key.new(Termisu::Input::Key::Enter)).should be_true
    h.type("curl https://a.test/1 ;")
    h.press(Termisu::Input::Key::Enter).should eq(:open)
    h.type("curl https://a.test/2")
    h.commits.should eq(0)
    ov.pasting = -> { false }
    h.press(Termisu::Input::Key::Enter).should eq(:closed)
    ov.text.should eq("curl https://a.test/1 ;\ncurl https://a.test/2")
  end

  it "keeps the card and the text up when the commit closure refuses the paste" do
    ov = CurlPasteOverlay.new(:repeater)
    h = OverlayHarness.new(ov, commit: false)
    h.type("curl -d @f https://a.test/")
    h.press(Termisu::Input::Key::Enter).should eq(:open)
    h.commits.should eq(1)
    ov.text.should eq("curl -d @f https://a.test/")
  end

  # A command carrying a big --data-raw is the paste the keystroke path is quadratic in.
  it "takes a bracketed paste whole, as one edit" do
    ov = CurlPasteOverlay.new(:repeater)
    ov.accepts_bulk_paste?.should be_true
    ov.paste_text("curl https://a.test/ \\\n  --data-raw '#{"x" * 50_000}'").should be_true
    ov.text.lines.size.should eq(2)
    ov.preview.first.should eq("POST https://a.test/")
  end

  it "esc asks before discarding typed text, and an untouched click away dismisses" do
    h = OverlayHarness.new(CurlPasteOverlay.new(:repeater))
    h.type("curl https://a.test/")
    h.press(Termisu::Input::Key::Escape).should eq(:open)
    h.overlay.as(CurlPasteOverlay).discard_armed?.should be_true
    # Pasting more text disarms the pending discard so the next esc asks again.
    h.overlay.as(CurlPasteOverlay).paste_text(" -H 'X-Test: 1'").should be_true
    h.overlay.as(CurlPasteOverlay).discard_armed?.should be_false
    h.press(Termisu::Input::Key::Escape).should eq(:open)
    h.press(Termisu::Input::Key::Escape).should eq(:closed)
    h.commits.should eq(0)
    away = OverlayHarness.new(CurlPasteOverlay.new(:repeater))
    away.overlay.handle_click(away.area, 0, 0).should eq(:cancel)
  end

  describe ".describe" do
    it "names the request a commit would open, and counts its notes" do
      line, ok = CurlPasteOverlay.describe("curl -k https://acme.test/p -d x")
      ok.should be_true
      line.should eq("POST https://acme.test/p · 1 note")
      CurlPasteOverlay.describe("curl --http2 https://acme.test/").should eq({"GET https://acme.test/ (h2)", true})
    end

    it "counts the requests of a multi-command paste" do
      CurlPasteOverlay.describe("curl https://a.test/1; curl https://a.test/2").should eq({"2 requests", true})
    end

    it "says a paste over the Repeater tab cap will not open, and History takes it" do
      many = (1..(Runner::BATCH_SUBTAB_CAP + 1)).map { |i| "curl https://a.test/#{i}" }.join("\n")
      line, ok = CurlPasteOverlay.describe(many, :repeater)
      ok.should be_false
      line.should contain("cap")
      CurlPasteOverlay.describe(many, :history).last.should be_true
    end

    it "says why a paste would be refused, and when it is waiting for more" do
      line, ok = CurlPasteOverlay.describe("curl -T up.bin https://a.test/")
      ok.should be_false
      line.should contain("local file")
      CurlPasteOverlay.describe("curl 'https://a.test/").should eq({"… the command continues on the next line", false})
      CurlPasteOverlay.describe("").last.should be_false
    end

    it "renders hostile URL bytes as a refusal instead of raising" do
      line, ok = CurlPasteOverlay.describe(%q(curl $'http://\xff.test/'))
      ok.should be_false
      line.should start_with("✗ ")

      ov = CurlPasteOverlay.new(:repeater)
      ov.paste_text(%q(curl $'http://\xff.test/'))
      OverlayHarness.new(ov).render
    end

    it "handles an overflowing shell escape on Enter without raising" do
      ov = CurlPasteOverlay.new(:repeater)
      ov.paste_text(%q(curl http://h/ -H $'X: \U80000000'))
      ov.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Enter)).should eq(:commit)
    end
  end

  it "renders its placeholder, and the preview line under a paste" do
    ov = CurlPasteOverlay.new(:repeater)
    h = OverlayHarness.new(ov)
    ov.render(Screen.new(MemoryBackend.new(80, 24)), h.area)
    h.type("curl https://acme.test/x")
    ov.render(Screen.new(MemoryBackend.new(80, 24)), h.area)
    ov.preview.first.should eq("GET https://acme.test/x")
  end
end

describe "CurlPasteOverlay hint on an 80-column row" do
  it "keeps the key that opens the request" do
    ov = CurlPasteOverlay.new(:repeater)
    Chrome.status_row(Overlay.footer(ov), ov.title).should match(/(?:Enter|↵):Open in Repeater/)
    ov = CurlPasteOverlay.new(:history)
    Chrome.status_row(Overlay.footer(ov), ov.title).should contain("Enter:Import")
  end
end
