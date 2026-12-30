require "../support/tui_probes"
require "../spec_helper"
require "../support/memory_backend"
require "../support/overlay_harness"

include Gori::Tui

# The card ↵ opens on a ring row that carries a `detail` (#1090) — the long form the
# 60-column notification row could only clip. Read-only: it never answers :commit, so every
# example here asserts `commits == 0` wherever the card leaves, and what it renders is
# asserted against a MemoryBackend rather than against the overlay's own state — the whole
# point of the card is that the operator can SEE the paragraph.
#
# Driven through OverlayHarness, which replays the Runner's generic dispatch (see
# spec/support/overlay_harness.cr).

private def note(summary : String, detail : String?, level : Symbol = :warn,
                 source : String = "agent:claude-code") : Notifications::Note
  Notifications.new.push(level, summary, nil, source: source, detail: detail)
end

# `line0` … `lineN-1`, one per row once wrapped — a body whose windowing can be read off
# the screen without counting columns.
private def numbered(n : Int32) : String
  (0...n).map { |i| "line#{i}" }.join("\n")
end

describe Gori::Tui::NoteDetailOverlay do
  it "exposes the chrome the shell's collapsed ladders read off an overlay" do
    OverlayHarness.new(NoteDetailOverlay.new(note("summary", "detail")))
      .assert_chrome(OverlayKind::NoteDetail, "NOTE")
  end

  it "draws the summary as the heading, with who/what/when under it" do
    n = note("the login flow still 302s to /sso", "Retried with the captured cookie jar.")
    h = OverlayHarness.new(NoteDetailOverlay.new(n))
    box = h.box.not_nil!
    mb = h.render

    mb.row(box.y + 1).should contain("the login flow still 302s to /sso")
    # The row could not say WHO or at what level without spending the columns the message
    # needs; the card has the room, so it says both, plus the age.
    meta = mb.row(box.y + 2)
    meta.should contain("warn")
    meta.should contain("claude-code") # "agent:claude-code" → the name is the useful half
    mb.row(box.y + 4).should contain("Retried with the captured cookie jar.")
  end

  it "wraps the detail to the card's columns rather than clipping it" do
    # The failure this card exists to fix: everything past the row's width was simply not
    # reachable. Two words each too long to share a line at the card's 68-column body.
    a = "a" * 60
    b = "b" * 60
    h = OverlayHarness.new(NoteDetailOverlay.new(note("summary", "#{a} #{b}")))
    box = h.box.not_nil!
    mb = h.render
    mb.row(box.y + 4).should contain(a)
    mb.row(box.y + 5).should contain(b) # …on the NEXT row, not truncated with an ellipsis
    mb.contains?("…").should be_false
  end

  it "scrolls a detail longer than the card, and ↑/↓ move the window" do
    ov = NoteDetailOverlay.new(note("summary", numbered(30)))
    h = OverlayHarness.new(ov)
    box = h.box.not_nil!
    top = box.y + 4
    h.render.row(top).should contain("line0")

    3.times { h.press(Termisu::Input::Key::Down).should eq(:open) }
    h.render.row(top).should contain("line3")
    h.press(Termisu::Input::Key::Up).should eq(:open)
    h.render.row(top).should contain("line2")

    # …and never past the top, where a bare `@scroll -= 1` would run negative.
    10.times { h.press(Termisu::Input::Key::Up) }
    ov.scroll.should eq(0)
    h.commits.should eq(0)
  end

  it "pages by the rows the last frame drew, and Home/End go to the ends" do
    # `Overlay#page_key`'s list contract: ⇞/⇟ step one DRAWN page — the height a
    # hard-coded number would disagree with the moment the terminal is a different size.
    ov = NoteDetailOverlay.new(note("summary", numbered(60)))
    h = OverlayHarness.new(ov)
    box = h.box.not_nil!
    top = box.y + 4
    page = box.bottom - 1 - top # the body band this card was given
    h.render                    # stamps the page step

    h.press(Termisu::Input::Key::PageDown).should eq(:open)
    h.render.row(top).should contain("line#{page}")
    h.press(Termisu::Input::Key::PageUp).should eq(:open)
    h.render.row(top).should contain("line0")

    h.press(Termisu::Input::Key::End).should eq(:open)
    h.render.row(box.bottom - 2).should contain("line59") # the tail, clamped on the draw path
    ov.scroll.should eq(60 - page)

    h.press(Termisu::Input::Key::Home).should eq(:open)
    h.render.row(top).should contain("line0")
    h.commits.should eq(0)
  end

  it "the wheel scrolls (the base handle_wheel delegates to move)" do
    ov = NoteDetailOverlay.new(note("summary", numbered(30)))
    OverlayHarness.new(ov).wheel(3)
    ov.scroll.should eq(3)
  end

  it "esc closes without committing" do
    h = OverlayHarness.new(NoteDetailOverlay.new(note("summary", "detail")))
    h.press(Termisu::Input::Key::Escape).should eq(:closed)
    h.commits.should eq(0)
  end

  it "y copies the summary AND the detail, and says so in the hint" do
    ov = NoteDetailOverlay.new(note("the login flow still 302s", "Retried with the jar.\nNo Set-Cookie."))
    # A copy that dropped the summary would lose the one line naming what the paragraph is
    # about; the ring row shows only that line, so the card owes the operator both.
    ov.copy_text.should eq("the login flow still 302s\n\nRetried with the jar.\nNo Set-Cookie.")

    prev = Gori::Settings.clipboard_osc52?
    begin
      # OFF, so the example writes nothing to the tty Clipboard resolves (`TtyOut`): the
      # verdict is what this asserts, and `Clipboard.copy` reports it either way.
      Gori::Settings.clipboard_osc52 = false
      h = OverlayHarness.new(ov)
      h.press(Termisu::Input::Key::LowerY, 'y').should eq(:open)
      ov.footer_text.should contain("copied")
      h.commits.should eq(0)
      # The flash lasts until the next key, like the notification centre's.
      h.press(Termisu::Input::Key::Down).should eq(:open)
      ov.footer_text.should_not contain("copied")
    ensure
      Gori::Settings.clipboard_osc52 = prev
    end
  end

  it "never copies on ^Y or ⌥Y — a chord is not a mnemonic" do
    ov = NoteDetailOverlay.new(note("summary", "detail"))
    # `Event::Key#char` is `@char || key.to_char`, so ^Y arrives carrying 'y'.
    ov.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerY,
      Termisu::Input::Modifier::Ctrl)).should eq(:stay)
    ov.footer_text.should_not contain("copied")
  end

  it "shows a bare note's one line in full, wrapped, when there is no detail" do
    # Reachable from the ring: a note with nowhere to jump opens this card, because its row
    # clipped the line and copying it out was the only way to read the rest.
    long = "network: no gori upstream proxy is set, so the environment's proxy is used for every " \
           "request gori sends itself and the operator should know which one that is"
    ov = NoteDetailOverlay.new(note(long, nil))
    ov.copy_text.should eq(long)
    h = OverlayHarness.new(ov)
    h.rendered?("(no detail)").should be_false
    h.rendered?("which one that is").should be_true
    # Once: the line is the body, so the card has no heading repeating it.
    mb = h.render
    (0...24).count { |y| mb.row(y).includes?("network: no gori upstream") }.should eq(1)
  end

  it "declines to draw — and dismisses a click — in a window too small for the card" do
    # The overlay_box → nil path. OverlayHarness::DEFAULT_AREA is the whole screen, so this
    # is unreachable through the default; pass an area that forces it. :cancel, never the
    # :commit that would look like the card had acted.
    tiny = Gori::Tui::Rect.new(0, 0, 29, 6)
    ov = NoteDetailOverlay.new(note("summary", "detail"))
    ov.overlay_box(tiny).should be_nil
    ov.handle_click(tiny, 5, 3).should eq(:cancel)

    h = OverlayHarness.new(ov, area: tiny)
    h.rendered?("note detail needs").should be_true
    h.click(5, 3).should eq(:closed)
    h.commits.should eq(0)
  end

  it "still draws in the rect the shell actually passes (layout.body)" do
    # Production hands an overlay `layout.body` — 6 rows shorter and offset from the screen.
    body = Gori::Tui::Rect.new(2, 4, 76, 18)
    h = OverlayHarness.new(NoteDetailOverlay.new(note("summary", numbered(30))), area: body)
    box = h.box.not_nil!
    box.y.should be >= body.y
    box.bottom.should be <= body.bottom
    h.render.row(box.y + 4).should contain("line0")
  end
end

describe Gori::Tui::TextDetailOverlay do
  it "retains empty fields and drops just the CR immediately before each line end" do
    body = "\r\r\n\n한국어\r\nآخر\r"
    TextDetailOverlay.wrap_text(body, 80).should eq(["\r", "", "한국어", "آخر"])
    TextDetailOverlay.wrap_text("a\n\n", 0).should eq(["a", "", ""])
    TextDetailOverlay.wrap_text("", 0).should eq([""])
  end

  it "counts source characters afresh after byte fragments were joined" do
    body = ["\u0600", "\xc3", "\xa9"].join
    rows = TextDetailOverlay.wrap_text(body, 80)
    rows.should eq(["\u0600é"])
    rows.first.size.should eq(2)
  end

  it "wraps long printable tokens in a multilingual paragraph without dropping the tail" do
    token = "x" * 8193
    rows = TextDetailOverlay.wrap_text("문 " + token, 64)
    rows.first.should eq("문")
    rows[1, 128].all? { |row| row == "x" * 64 }.should be_true
    rows.last.should eq("x")
    rows.size.should eq(130)
  end

  it "keeps combining characters, wide glyphs and labelled controls on their original rows" do
    TextDetailOverlay.wrap_text("한글" * 40, 5).should eq(Array.new(40, "한글"))
    TextDetailOverlay.wrap_text("e\u0301👨‍👩‍👧‍👧a", 3).should eq(["e\u0301👨‍👩‍👧‍👧", "a"])
    TextDetailOverlay.wrap_text("A\tB", 1).should eq(["A", "\t", "B"])
  end

  it "keeps the empty words surrounding printable wrap boundaries" do
    TextDetailOverlay.wrap_text("abc  def  ", 3).should eq(["abc", "", "def", " "])
    TextDetailOverlay.wrap_text("a  b", 1).should eq(["a", "", "b"])
    TextDetailOverlay.wrap_text("  xyz", 2).should eq([" ", "xy", "z"])
    TextDetailOverlay.wrap_text("한 두 글자", 5).should eq(["한 두", "글자"])
  end

  it "honours page keys before painting and reuses the last requested width" do
    body = "y" * 145
    view = NoteDetailOverlay.new(note("book", body))
    view.entry_count.should eq(3)
    narrow = view.lines(25)
    view.entry_count.should eq(6)
    view.lines(25).same?(narrow).should be_true
    view.lines(68).join.should eq(body)
    view.entry_count.should eq(3)
    NoteDetailOverlay.new(note("book", body)).lines(25).should eq(narrow)
  end
end

describe "empty detail rows" do
  it "retains independent blank rows at all widths including zero" do
    [0, 1, 20, Int32::MAX].each do |width|
      TextDetailOverlay.wrap_text("\r\n\n\r", width).should eq(["", "", ""])
      TextDetailOverlay.wrap_text("", width).should eq([""])
    end
  end
end

describe "text detail layout" do
  it "honours the last requested width across hidden and visible frames" do
    body = "x" * 145
    view = NoteDetailOverlay.new(note("item", body))
    view.entry_count.should eq(3)
    view.overlay_box(Rect.new(0, 0, 24, 11)).should be_nil
    view.entry_count.should eq(10)
    narrow = view.lines(16)
    view.overlay_box(Rect.new(0, 0, 24, 11)).should be_nil
    view.lines(16).same?(narrow).should be_true
    view.overlay_box(Rect.new(0, 0, 80, 8)).should be_nil
    view.entry_count.should eq(3)
    view.overlay_box(Rect.new(0, 0, 40, 12)).should_not be_nil
    view.entry_count.should eq(5)
    view.lines(32).join.should eq(body)
  end

  it "wraps printable slices independently across CRLF and empty lines" do
    body = "abcd efghi\r\n\r\n123456789\r\n"
    TextDetailOverlay.wrap_text(body, 4).should eq(["abcd", "efgh", "i", "", "1234", "5678", "9", ""])
  end

  it "preserves the last partial token and spaces around wide words" do
    body = "한글한글한 a  b"
    TextDetailOverlay.wrap_text(body, 4).should eq(["한글", "한글", "한 a", " b"])
  end

  it "keeps a combining sequence intact when an exact fit is followed by another word" do
    cluster = "e\u0301"
    body = ("한" + cluster) * 3 + " x"
    TextDetailOverlay.wrap_text(body, 3).should eq(["한" + cluster, "한" + cluster, "한" + cluster, "x"])
  end
end
