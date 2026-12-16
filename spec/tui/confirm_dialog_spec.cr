require "../support/tui_probes"
require "../spec_helper"
require "../support/memory_backend"
require "../support/overlay_harness"

include Gori::Tui

private def render_dialog(dlg : ConfirmDialog, w = 60, h = 20) : MemoryBackend
  backend = MemoryBackend.new(w, h)
  dlg.render(Screen.new(backend), Rect.new(0, 0, w, h))
  backend
end

describe Gori::Tui::ConfirmDialog do
  it "tracks the selected button and withholds confirmation while the message is hidden" do
    dialog = ConfirmDialog.new("DELETE", "Sure?", confirm_label: "delete")
    footer = -> {
      backend = MemoryBackend.new(90, 1)
      Overlay.footer(dialog).as(HintRow).draw(Screen.new(backend), 0, 0, 90)
      backend.row(0)
    }
    render_dialog(dialog)
    footer.call.should contain("Enter:cancel")
    dialog.move
    footer.call.should contain("Enter:delete")
    render_dialog(dialog, 10, 3)
    footer.call.should_not contain("Enter:delete")
    footer.call.should contain("Make window taller")
    backend = MemoryBackend.new(40, 1)
    Chrome.render_status(Screen.new(backend), Rect.new(0, 0, 40, 1),
      focus: dialog.title, hints: Overlay.footer(dialog), companion: Mascot::Frame.new)
    line = backend.row(0)
    line.should contain("taller")
    line.should contain("Esc:cancel")
    line.should_not contain(":delete")
    backend.fg_at(line.index!("taller"), 0).should eq(Theme.yellow)
  end

  it "defaults to the cancel (safe) selection" do
    ConfirmDialog.new("DELETE", "Sure?").confirm_selected?.should be_false
  end

  it "toggles the selection with move" do
    dlg = ConfirmDialog.new("DELETE", "Sure?")
    dlg.move
    dlg.confirm_selected?.should be_true
    dlg.move
    dlg.confirm_selected?.should be_false
  end

  it "renders the heading, every message line, and both buttons" do
    dlg = ConfirmDialog.new("DELETE PROJECT", %(Delete "demo"?\nIrreversible.), confirm_label: "delete")
    backend = render_dialog(dlg)
    backend.contains?("DELETE PROJECT").should be_true
    backend.contains?(%(Delete "demo"?)).should be_true
    backend.contains?("Irreversible.").should be_true
    backend.contains?("delete").should be_true
    backend.contains?("cancel").should be_true
  end

  it "no-ops rendering into a too-small area" do
    dlg = ConfirmDialog.new("X", "Y")
    # 10x3 is below the minimum card size — must not raise.
    backend = MemoryBackend.new(10, 3)
    dlg.render(Screen.new(backend), Rect.new(0, 0, 10, 3))
    backend.contains?("X").should be_false
  end

  # The card caps at 60 columns and insets each message line by 3 either side, so a line past
  # 54 columns used to be handed to `Screen#text` and CLIPPED with '…'. Every one of #897's
  # two-line confirms ran past it and lost its second clause — `CLOSE FUZZER` drew "…private
  # temporary spool, and eve…" and dropped "ry saved run are deleted.", which is the only
  # warning that closing a fuzz sub-tab destroys every permanently saved run.
  it "wraps a long message line instead of clipping its tail" do
    dlg = ConfirmDialog.new("CLOSE FUZZER",
      "Close fuzz session?\nIts template/config, private temporary spool, " \
      "and every saved run are deleted.")
    backend = render_dialog(dlg, 120, 24)
    backend.contains?("Its template/config, private temporary spool, and").should be_true
    # The clause that names the consequence survives on the next row, whole — not an
    # ellipsis where the verb was.
    backend.contains?("every saved run are deleted.").should be_true
    backend.contains?("…").should be_false
  end

  # `overlay_box`'s doc claims IDENTICAL sizing to render. Wrapping adds lines, so the card
  # has to grow with them — otherwise the extra rows land on the frame or below it.
  it "grows the card to hold every wrapped line" do
    short = ConfirmDialog.new("T", "one line")
    long = ConfirmDialog.new("T",
      "a sentence deliberately far longer than the fifty-four columns this card can draw on one row")
    area = Rect.new(0, 0, 120, 24)
    long.overlay_box(area).h.should be > short.overlay_box(area).h

    backend = MemoryBackend.new(120, 24)
    long.render(Screen.new(backend), area)
    box = long.overlay_box(area)
    # Every drawn message row sits inside the card, above the button row.
    drawn = (box.y + 2...box.bottom - 3).count { |y| !backend.row(y)[box.x + 3, box.w - 6].blank? }
    drawn.should be >= 2
  end

  it "reports whether a message is fully visible before a confirmation can proceed" do
    disclosure = ConfirmDialog.new("EXPORT PROJECT",
      "Contains captured requests, session values, environment values, and upstream proxy credentials. " \
      "The archive copies the complete database as stored and is not redacted.",
      confirm_label: "export", danger: false)
    disclosure.message_fits?(Rect.new(0, 0, 100, 30)).should be_true
    disclosure.message_fits?(Rect.new(0, 0, 100, 8)).should be_false
    disclosure.message_fits?(Rect.new(0, 0, 17, 30)).should be_false
  end

  # Measured in terminal COLUMNS, not characters. A Hangul syllable is two cells, so 40 of
  # them are 80 columns and have to wrap even though the character count is well under the
  # budget — a character-counted wrap would hand `Screen#text` a line it then clips.
  it "wraps on drawn width, not character count" do
    dlg = ConfirmDialog.new("T", "한" * 40)
    backend = render_dialog(dlg, 120, 24)
    backend.contains?("…").should be_false
    box = dlg.overlay_box(Rect.new(0, 0, 120, 24))
    rows = (box.y + 2...box.bottom - 3).count { |y| backend.row(y).includes?("한") }
    rows.should be >= 2
  end

  # A single token wider than the card is cut, not ellipsised: an over-long word in a confirm
  # is a URL / project name / payload, and its tail is the half that identifies it.
  it "hard-splits a word wider than the card" do
    word = "A" * 120
    dlg = ConfirmDialog.new("T", word)
    backend = render_dialog(dlg, 120, 24)
    backend.contains?("…").should be_false
    box = dlg.overlay_box(Rect.new(0, 0, 120, 24))
    drawn = (box.y + 2...box.bottom - 3).sum do |y|
      backend.row(y)[box.x + 3, box.w - 6].count('A')
    end
    drawn.should eq(120)
  end
end

# ConfirmDialog is the archetype the Overlay seam was modelled on, and the only modal
# routinely raised from INSIDE another one — so its contract carries two things nothing
# else does: `y`/`n` as first-class accept/reject keys, and the return-to state the shell
# reads to put the parent modal back up.
describe "ConfirmDialog — Overlay contract" do
  it "supplies the chrome the shell's collapsed title/hint ladders read off it" do
    # The badge is the constant "CONFIRM" — the card's varying heading ("DELETE ISSUE")
    # must NOT leak into the top bar, which is exactly what a `title` getter would do.
    h = OverlayHarness.new(ConfirmDialog.new("DELETE ISSUE", "Sure?"))
    h.assert_chrome(OverlayKind::Confirm, "CONFIRM")
    h.overlay.as(ConfirmDialog).heading.should eq("DELETE ISSUE")
  end

  it "commits on y and cancels on n / esc" do
    yes = OverlayHarness.new(ConfirmDialog.new("T", "m"))
    yes.press(Termisu::Input::Key::LowerY).should eq(:closed)
    yes.commits.should eq(1)

    no = OverlayHarness.new(ConfirmDialog.new("T", "m"))
    no.press(Termisu::Input::Key::LowerN).should eq(:closed)
    no.commits.should eq(0)

    esc = OverlayHarness.new(ConfirmDialog.new("T", "m"))
    esc.press(Termisu::Input::Key::Escape).should eq(:closed)
    esc.commits.should eq(0)
  end

  # The safe default is the whole point of this modal: a reflexive ↵ must NEVER destroy
  # anything. Both branches are asserted, because a spec that only pressed ↵ after moving
  # would still pass if the default flipped to :confirm.
  it "acts on the selection for ↵ — cancel by default, confirm once moved onto it" do
    plain = OverlayHarness.new(ConfirmDialog.new("T", "m"))
    plain.overlay.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Enter)).should eq(:cancel)

    moved = OverlayHarness.new(ConfirmDialog.new("T", "m"))
    moved.press(Termisu::Input::Key::Right) # ←/→/tab all just flip the two buttons
    moved.overlay.as(ConfirmDialog).confirm_selected?.should be_true
    moved.press(Termisu::Input::Key::Enter).should eq(:closed)
    moved.commits.should eq(1)
  end

  # Driven with REAL Input::Keys, not the harness's `type` (which rides every char on
  # LowerA): `y`/`n` branch on the key, so a char-only spec would prove nothing about the
  # neighbouring letters actually reaching the confirm.
  it "swallows every other key so nothing leaks to the view behind the card" do
    h = OverlayHarness.new(ConfirmDialog.new("T", "m"))
    [Termisu::Input::Key::LowerQ, Termisu::Input::Key::LowerZ,
     Termisu::Input::Key::LowerD, Termisu::Input::Key::Space].each do |k|
      h.press(k).should eq(:open)
      # Checked per key, not once at the end: `move` is a direction-ignoring TOGGLE, so an
      # even number of stray moves lands back on the default and a single trailing
      # assertion would see nothing.
      h.overlay.as(ConfirmDialog).confirm_selected?.should be_false
    end
    h.commits.should eq(0)
  end

  # The base default routes a wheel notch to `move`, which HERE flips the lit button — a
  # stray scroll must never re-aim a destructive choice onto the danger button. The
  # pre-seam shell had no wheel arm for :confirm either.
  it "keeps the selected button while scrolling" do
    h = OverlayHarness.new(ConfirmDialog.new("T", "m"))
    h.wheel(3) # ONE notch: `move` toggles regardless of direction, so two would cancel out
    h.overlay.as(ConfirmDialog).confirm_selected?.should be_false
  end

  it "routes clicks: the buttons act, the card body holds, outside dismisses" do
    dlg = ConfirmDialog.new("DELETE", "Delete this?", confirm_label: "delete")
    h = OverlayHarness.new(dlg)
    h.render
    box = h.box.not_nil!
    confirm_rect, cancel_rect = dlg.button_rects(box)
    # Pin the row against the box, not against button_rects — handle_click resolves through
    # that same method, so a spec that only asks it where the buttons are would follow them
    # anywhere they moved, including off the card's last drawn line.
    confirm_rect.y.should eq(box.bottom - 3)
    cancel_rect.y.should eq(box.bottom - 3)

    dlg.handle_click(h.area, confirm_rect.x, confirm_rect.y).should eq(:commit)
    dlg.handle_click(h.area, cancel_rect.x, cancel_rect.y).should eq(:cancel)
    # In the box but off both buttons: a destructive action needs the button itself.
    dlg.handle_click(h.area, box.x + 2, box.y + 1).should eq(:stay)
    dlg.handle_click(h.area, box.x - 1, box.y - 1).should eq(:cancel)
  end

  # An undrawn card has an empty box (see overlay_box), so a click must dismiss rather
  # than land on a phantom button — firing a destructive action on a modal the user
  # cannot even see.
  it "dismisses a click when the area is too small to draw the card" do
    dlg = ConfirmDialog.new("T", "msg")
    tiny = Rect.new(0, 0, 12, 4)
    dlg.handle_click(tiny, 6, 2).should eq(:cancel)
  end

  # The other half of what @confirm_return used to hold in the Runner: `on_close` is what
  # the shell runs after dropping the modal, so a confirm raised from inside another one
  # puts that one back. Nil by default — a palette-launched confirm lands on the bare body.
  it "leaves on_close unset until an open-site asks for a parent restore" do
    ConfirmDialog.new("T", "m").on_close.should be_nil
  end

  # Runner#confirm hangs BOTH halves of the old run_confirm off this hook — the parent
  # restore and the action itself — so it has to fire on either way out. Asserted through
  # the harness (which mirrors close_active_overlay) and against the closure's OWN side
  # effect, not the harness's `closes` counter, which increments per close however the
  # overlay behaves.
  it "runs its on_close when the shell closes it, on cancel and on accept alike" do
    ran = [] of Symbol

    cancelled = OverlayHarness.new(ConfirmDialog.new("T", "m"))
    cancelled.overlay.on_close = -> { ran << :cancelled; nil }
    cancelled.press(Termisu::Input::Key::Escape).should eq(:closed)
    ran.should eq([:cancelled])

    accepted = OverlayHarness.new(ConfirmDialog.new("T", "m"))
    accepted.overlay.on_close = -> { ran << :accepted; nil }
    accepted.press(Termisu::Input::Key::LowerY).should eq(:closed)
    ran.should eq([:cancelled, :accepted])
  end

  it "does not run on_close while it stays up" do
    h = OverlayHarness.new(ConfirmDialog.new("T", "m"))
    ran = 0
    h.overlay.on_close = -> { ran += 1; nil }
    h.press(Termisu::Input::Key::Right).should eq(:open) # a button move keeps it open
    ran.should eq(0)
  end
end

# A confirmation the operator cannot READ is the failure mode this card exists to prevent, and
# it had one: `render` demanded `lines.size + 6` rows and drew NOTHING below that, while
# `handle_key` went on answering. Reproduced live on an 80x12 terminal (`layout.body` = 6 rows)
# — `⇧X Clear history` showed no heading, no count and no "This can't be undone", and `y` still
# deleted all 143 flows. The card degrades now, and refuses to be answered when it cannot.
describe "ConfirmDialog on a short pane" do
  # 80x12 is inside `Layout.usable?` (40x8), so this is a size the app renders at.
  it "still draws the heading, the buttons and as much of the message as fits" do
    dlg = ConfirmDialog.new("CLEAR HISTORY",
      "Delete ALL 143 History flows for this project?\nThis can't be undone.",
      confirm_label: "clear")
    backend = render_dialog(dlg, 76, 6) # `layout.body` on an 80x12 terminal
    backend.contains?("CLEAR HISTORY").should be_true
    backend.contains?("clear").should be_true
    backend.contains?("cancel").should be_true
    # The first wrapped line stays readable; the rest is reachable by scrolling.
    backend.contains?("Delete ALL 143 History flows").should be_true
    backend.contains?("…").should be_false
  end

  it "keeps the message and both clickable buttons down to MIN_H" do
    dlg = ConfirmDialog.new("CLEAR HISTORY", "Delete ALL 143 History flows?", confirm_label: "clear")
    (ConfirmDialog::MIN_H..7).each do |h|
      backend = render_dialog(dlg, 76, h)
      area = Rect.new(0, 0, 76, h)
      backend.contains?("CLEAR HISTORY").should be_true
      backend.contains?(dlg.message).should be_true
      dlg.message_fits?(area).should be_true
      y = backend.grid.index(&.join.includes?("[y] clear")).not_nil!
      dlg.handle_click(area, backend.row(y).index!("[y] clear"), y).should eq(:commit)
      dlg.handle_click(area, backend.row(y).index!("[n] cancel"), y).should eq(:cancel)
    end
  end

  it "refuses to commit while it is not on screen, and stays up so a resize can rescue it" do
    dlg = ConfirmDialog.new("CLEAR HISTORY", "Delete ALL 143 History flows?", confirm_label: "clear")
    short = Rect.new(0, 0, 76, ConfirmDialog::MIN_H - 1)
    dlg.render(Screen.new(MemoryBackend.new(76, 8)), short)

    y = Termisu::Event::Key.new(Termisu::Input::Key::LowerY)
    dlg.accepts_key?(y, short).should be_false
    dlg.accepts_key?(Termisu::Event::Key.new(Termisu::Input::Key::Escape), short).should be_true
    dlg.handle_key(y).should eq(:stay)
    dlg.move # lights confirm (a danger card opens on cancel)
    dlg.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Enter)).should eq(:cancel)
    # esc still gets the operator out of a modal they cannot read.
    dlg.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Escape)).should eq(:cancel)

    # A taller window puts the card back, and the same key is then a real answer.
    full = Rect.new(0, 0, 76, 18)
    dlg.render(Screen.new(MemoryBackend.new(76, 24)), full)
    dlg.accepts_key?(y, full).should be_true
    dlg.handle_key(y).should eq(:commit)
  end

  # `overlay_box`'s doc promises IDENTICAL sizing to render, and the click path reads it: a box
  # for a card that was not drawn would put the destructive button under a phantom cell.
  it "reports an empty box exactly when it declines to draw" do
    dlg = ConfirmDialog.new("T", "m")
    dlg.overlay_box(Rect.new(0, 0, 76, ConfirmDialog::MIN_H - 1)).empty?.should be_true
    dlg.overlay_box(Rect.new(0, 0, 17, 24)).empty?.should be_true
    dlg.overlay_box(Rect.new(0, 0, 76, ConfirmDialog::MIN_H)).empty?.should be_false
  end
end

describe "ConfirmDialog scrollable disclosure" do
  it "requires the end of an overflowing message before keyboard or mouse confirmation" do
    dlg = ConfirmDialog.new("CLOSE FUZZER", "Close session?\nEvery saved run is deleted.")
    area = Rect.new(0, 0, 76, 6)
    backend = render_dialog(dlg, 76, 6)
    backend.contains?("Close session?").should be_true
    yes = Termisu::Event::Key.new(Termisu::Input::Key::LowerY)
    dlg.handle_key(yes).should eq(:stay)
    button, _ = dlg.button_rects(dlg.overlay_box(area))
    dlg.handle_click(area, button.x, button.y).should eq(:stay)
    dlg.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Down)).should eq(:stay)
    backend = render_dialog(dlg, 76, 6)
    backend.contains?("Every saved run is deleted.").should be_true
    dlg.handle_key(yes).should eq(:commit)
  end

  it "keeps a scrollable row above three stacked buttons on a 40×12 terminal" do
    area = Layout.compute(40, 12).body
    dlg = ConfirmDialog.new("DELETE", "First line\nLast line", alt_label: "cursor row")
    backend = MemoryBackend.new(40, 12)
    dlg.render(Screen.new(backend), area)
    backend.contains?("First line").should be_true
    backend.contains?("↓").should be_true
    backend.contains?("Last line").should be_false
    dlg.message_fits?(area).should be_false
    alt = Termisu::Event::Key.new(Termisu::Input::Key::LowerC)
    dlg.handle_key(alt).should eq(:stay)
    dlg.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Down))
    dlg.handle_key(alt).should eq(:stay)
    dlg.render(Screen.new(backend), area)
    backend.contains?("Last line").should be_true
    backend.contains?("↓").should be_false
    backend.contains?("[y] confirm").should be_true
    backend.contains?("[n] cancel").should be_true
    y = backend.grid.index(&.join.includes?("[c] cursor row")).not_nil!
    dlg.handle_click(area, backend.row(y).index!("[c] cursor row"), y).should eq(:commit)
    dlg.alt_selected?.should be_true
  end

  it "ignores a click at the new button position until the resized card is drawn" do
    dlg = ConfirmDialog.new("DELETE", "First line\nLast line")
    render_dialog(dlg)
    area = Rect.new(0, 0, 76, 6)
    button, _ = dlg.button_rects(dlg.overlay_box(area))
    dlg.handle_click(area, button.x, button.y).should eq(:stay)
    dlg.confirm_selected?.should be_false
  end

  it "scrolls one page at most per wheel notch without changing the selected button" do
    dlg = ConfirmDialog.new("DELETE", "First line\nMiddle warning\nLast line")
    yes = Termisu::Event::Key.new(Termisu::Input::Key::LowerY)
    render_dialog(dlg, 76, 4)
    dlg.handle_wheel(3)
    render_dialog(dlg, 76, 4).contains?("Middle warning").should be_true
    dlg.handle_key(yes).should eq(:stay)
    dlg.handle_wheel(3)
    render_dialog(dlg, 76, 4).contains?("Last line").should be_true
    dlg.confirm_selected?.should be_false
    dlg.handle_wheel(-3)
    dlg.handle_key(yes).should eq(:stay)
    render_dialog(dlg, 76, 4).contains?("Middle warning").should be_true
  end
end

describe "ConfirmDialog disclosure after resize" do
  it "blocks confirmation when no message row fits, then recovers on enlargement" do
    dlg = ConfirmDialog.new("DELETE", "All saved runs are deleted.")
    backend = render_dialog(dlg, 76, ConfirmDialog::MIN_H - 1)
    backend.contains?("esc to cancel").should be_true
    yes = Termisu::Event::Key.new(Termisu::Input::Key::LowerY)
    dlg.handle_key(yes).should eq(:stay)
    dlg.footer_text.should contain("taller")
    render_dialog(dlg, 76, 12)
    dlg.handle_key(yes).should eq(:commit)
  end
end

# The third button (`alt_label`, key `c`) the hidden-marks card answers "only the cursor row"
# with (reports/loop #4). Every way OUT of the card must still be a no-op: esc, `n`, a click
# off the card, ^C (which a modal receives instead of the quit handler) and a window too
# short to draw the card in.
private def alt_dialog(danger = false) : ConfirmDialog
  ConfirmDialog.new("SEND TO REPEATER", "Open in Repeater 1 marked flow?",
    confirm_label: "all 1", danger: danger, alt_label: "cursor row")
end

private def cd_key(k : Termisu::Input::Key, ctrl = false) : Termisu::Event::Key
  ctrl ? Termisu::Event::Key.new(k, Termisu::Input::Modifier::Ctrl) : Termisu::Event::Key.new(k)
end

describe "ConfirmDialog third button" do
  it "draws all three buttons and names the third key in the hint" do
    dlg = alt_dialog
    backend = render_dialog(dlg)
    backend.contains?("[y] all 1").should be_true
    backend.contains?("[c] cursor row").should be_true
    backend.contains?("[n] cancel").should be_true
    dlg.footer_text.should contain("c:cursor row")
  end

  it "commits the alt answer on `c`, and the confirm answer on `y`" do
    dlg = alt_dialog
    render_dialog(dlg)
    dlg.handle_key(cd_key(Termisu::Input::Key::LowerC)).should eq(:commit)
    dlg.alt_selected?.should be_true
    dlg.handle_key(cd_key(Termisu::Input::Key::LowerY)).should eq(:commit)
    dlg.alt_selected?.should be_false
    dlg.confirm_selected?.should be_true
  end

  it "never reads ^C as the cursor-row answer" do
    dlg = alt_dialog
    render_dialog(dlg)
    dlg.handle_key(cd_key(Termisu::Input::Key::LowerC, ctrl: true)).should eq(:stay)
    dlg.alt_selected?.should be_false
  end

  it "cancels on esc, `n` and a click off the card" do
    dlg = alt_dialog
    render_dialog(dlg)
    dlg.handle_key(cd_key(Termisu::Input::Key::Escape)).should eq(:cancel)
    dlg.handle_key(cd_key(Termisu::Input::Key::LowerN)).should eq(:cancel)
    dlg.handle_click(Rect.new(0, 0, 60, 20), 0, 0).should eq(:cancel)
  end

  it "refuses `c` on a window too short to draw the card" do
    dlg = alt_dialog
    render_dialog(dlg, 60, 3)
    dlg.handle_key(cd_key(Termisu::Input::Key::LowerC)).should eq(:stay)
    dlg.handle_key(cd_key(Termisu::Input::Key::Enter)).should eq(:cancel)
  end

  it "walks confirm → alt → cancel with the arrows, and ↵ answers what is lit" do
    dlg = alt_dialog
    render_dialog(dlg)
    dlg.confirm_selected?.should be_true # non-danger: the verb is lit
    dlg.handle_key(cd_key(Termisu::Input::Key::Right))
    dlg.alt_selected?.should be_true
    dlg.handle_key(cd_key(Termisu::Input::Key::Enter)).should eq(:commit)
    dlg.alt_selected?.should be_true
    dlg.handle_key(cd_key(Termisu::Input::Key::Right))
    dlg.handle_key(cd_key(Termisu::Input::Key::Enter)).should eq(:cancel)
    dlg.handle_key(cd_key(Termisu::Input::Key::Left))
    dlg.alt_selected?.should be_true
  end

  it "keeps a danger card's ↵ on cancel" do
    dlg = alt_dialog(danger: true)
    render_dialog(dlg)
    dlg.handle_key(cd_key(Termisu::Input::Key::Enter)).should eq(:cancel)
  end

  it "keeps all three labeled buttons visible and clickable at the minimum terminal width" do
    dlg = alt_dialog(danger: true)
    area = Rect.new(2, 3, 36, 14) # the body of a 40-column terminal
    backend = MemoryBackend.new(40, 20)
    dlg.render(Screen.new(backend), area)
    box = dlg.overlay_box(area)
    confirm, cancel = dlg.button_rects(box)
    alt = dlg.alt_rect(box).not_nil!

    { {confirm, "[y] all 1", :commit}, {alt, "[c] cursor row", :commit}, {cancel, "[n] cancel", :cancel} }.each do |(rect, label, result)|
      rect.x.should be > box.x
      rect.right.should be < box.right
      backend.row(rect.y)[rect.x, rect.w].should contain(label)
      dlg.handle_click(area, rect.x, rect.y).should eq(result)
    end
  end

  it "commits the alt answer on a click on its button" do
    dlg = alt_dialog
    area = Rect.new(0, 0, 60, 20)
    render_dialog(dlg)
    r = dlg.alt_rect(dlg.overlay_box(area)).not_nil!
    dlg.handle_click(area, r.x, r.y).should eq(:commit)
    dlg.alt_selected?.should be_true
  end

  it "is the two-button card, unchanged, without an alt label" do
    dlg = ConfirmDialog.new("DELETE", "Sure?")
    dlg.handle_key(cd_key(Termisu::Input::Key::LowerC)).should eq(:stay)
    dlg.alt_rect(dlg.overlay_box(Rect.new(0, 0, 60, 20))).should be_nil
    dlg.footer_text.should_not match(/(?:^| )c:/)
  end
end
