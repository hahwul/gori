require "../support/tui_probes"
require "../spec_helper"
require "../support/memory_backend"
require "../support/overlay_harness"

include Gori::Tui

private def store(*messages : String) : Notifications
  s = Notifications.new
  messages.each_with_index { |m, i| s.push(:info, m, Jobs::Goto.new(:history, i.to_i64)) }
  s
end

# The notification center is the one LIST modal in this batch: no form, no commit
# closure of its own state — ↵ hands the selected note to the shell's jump, and `c`
# empties the store it was handed. Driven through OverlayHarness, which replays the
# Runner's generic dispatch (see spec/support/overlay_harness.cr).
# The O(1) accessors the Companion polls every tick. It must never call `all`, which
# materialises a reversed copy of the whole ring 20x/second.
describe Gori::Tui::Notifications do
  it "reports 0 for latest_id on an empty buffer" do
    Notifications.new.latest_id.should eq(0)
    Notifications.new.latest.should be_nil
  end

  it "points latest at the most recent push" do
    s = Notifications.new
    s.push(:info, "a")
    last = s.push(:info, "b")
    s.latest_id.should eq(last.id)
    s.latest.should be(last) # same object, not a copy
  end

  it "still points at the newest after a retention trim" do
    prev = Gori::Settings.notify_retention
    begin
      Gori::Settings.notify_retention = 2
      s = Notifications.new
      last = nil.as(Notifications::Note?)
      5.times { |i| last = s.push(:info, "n#{i}") }
      # push trims with shift, so the newest is always the tail.
      s.latest_id.should eq(last.not_nil!.id)
      s.latest.not_nil!.message.should eq("n4")
    ensure
      Gori::Settings.notify_retention = prev
    end
  end

  it "drops latest_id back to 0 after clear" do
    s = Notifications.new
    s.push(:info, "a")
    s.clear
    s.latest_id.should eq(0)
    s.latest.should be_nil
  end
end

describe Gori::Tui::NotificationsOverlay do
  it "separates unread rows without making the boundary selectable or clickable" do
    s = store("older", "seen")
    s.mark_all_read
    s.push(:warn, "fresh")
    ov = NotificationsOverlay.new(s)
    h = OverlayHarness.new(ov)
    box = h.box.not_nil!
    image = h.render
    image.contains?("1 new · 3 items").should be_true
    image.row(box.y + 2).should contain("●")
    image.row(box.y + 3).should contain("Last read")
    image.row(box.y + 4).should_not contain("●")
    ov.entry_count.should eq(3)
    h.click_in_box(6, 3).should eq(:open)
    ov.selected_note.try(&.message).should eq("fresh")
    h.press(Termisu::Input::Key::Down)
    ov.selected_note.try(&.message).should eq("seen")
    h.click_in_box(6, 5).should eq(:closed)
    ov.selected_note.try(&.message).should eq("older")
  end

  it "keeps a short scrolled viewport and pointer hits aligned across the divider" do
    s = store("oldest", "older", "seen")
    s.mark_all_read
    4.times { |i| s.push(:info, "fresh #{i}") }
    ov = NotificationsOverlay.new(s)
    h = OverlayHarness.new(ov, area: Rect.new(0, 0, 32, 8))
    ov.set_selected(4)
    box = h.box.not_nil!
    image = h.render
    image.contains?("4 new").should be_true
    image.row(box.y + 2).should contain("fresh 0")
    image.row(box.y + 3).should contain("Last read")
    image.row(box.y + 4).should contain("seen")
    ov.row_at(box, box.x + 4, box.y + 3).should be_nil
    ov.row_at(box, box.x + 4, box.y + 4).should eq(4)
    h.press(Termisu::Input::Key::End)
    h.rendered?("Last read").should be_false
    ov.row_at(box, box.x + 4, box.y + 4).should eq(6)
    ov.gauge_row_at(box, box.right - 1, box.y + 2).should eq(0)
    ov.gauge_row_at(box, box.right - 1, box.y + 4).should eq(6)
    h.press(Termisu::Input::Key::Home)
    h.rendered?("fresh 3").should be_true
  end

  it "uses the current page's unread count and draws no divider for a single group" do
    s = Notifications.new
    s.push(:error, "earlier")
    s.mark_all_read
    ov = NotificationsOverlay.new(s)
    h = OverlayHarness.new(ov)
    h.rendered?("Last read").should be_false
    h.rendered?("●").should be_false
    s.push(:info, "info")
    s.push(:warn, "alert")
    h.rendered?("2 new").should be_true
    h.press(Termisu::Input::Key::LowerE, 'e')
    h.rendered?("1 new").should be_true
    h.rendered?("Last read").should be_true
    s.clear
    s.push(:warn, "replacement")
    ov.finish_reading
    s.unread.should eq(1)
    h.rendered?("Last read").should be_false
  end

  it "exposes the chrome the collapsed ladders used to hard-code" do
    OverlayHarness.new(NotificationsOverlay.new(store("a"))).assert_chrome(OverlayKind::Notifications, "NOTIFICATIONS")
  end

  it "offers Activity only for linked notes and resets the action after a failed jump" do
    ring = Notifications.new
    ring.push(:warn, "linked", detail: "details", event_id: 42_i64)
    ring.push(:info, "local")
    ov = NotificationsOverlay.new(ring)
    h = OverlayHarness.new(ov)
    actions = [] of Bool
    h.on_commit do
      actions << ov.activity_requested?
      false
    end
    h.press(Termisu::Input::Key::LowerA, 'a').should eq(:open)
    actions.should be_empty
    h.press(Termisu::Input::Key::LowerE, 'e')
    h.press(Termisu::Input::Key::LowerA, 'a', ctrl: true)
    h.press(Termisu::Input::Key::LowerA, 'a', alt: true)
    h.press(Termisu::Input::Key::LowerA, 'a')
    h.press(Termisu::Input::Key::Enter)
    actions.should eq([true, false])
  end

  it "↵ commits the SELECTED note, not just the first" do
    # Notes render newest-first, so pushing a,b,c lists them c,b,a — ↓ once lands on b.
    ov = NotificationsOverlay.new(store("a", "b", "c"))
    jumped = [] of String
    h = OverlayHarness.new(ov)
    h.on_commit do
      jumped << ov.selected_note.not_nil!.message
      true
    end

    h.press(Termisu::Input::Key::Down).should eq(:open)
    h.press(Termisu::Input::Key::Enter).should eq(:closed)
    jumped.should eq(["b"])
  end

  it "esc closes without running the jump" do
    h = OverlayHarness.new(NotificationsOverlay.new(store("a")))
    h.press(Termisu::Input::Key::Escape).should eq(:closed)
    h.commits.should eq(0)
  end

  it "c empties the shared store in place and stays open" do
    s = store("a", "b")
    h = OverlayHarness.new(NotificationsOverlay.new(s))
    h.press(Termisu::Input::Key::LowerC, 'c').should eq(:open)
    s.all.should be_empty
    h.commits.should eq(0)
  end

  it "^P runs the injected palette hop instead of committing or cancelling" do
    ov = NotificationsOverlay.new(store("a"))
    hops = 0
    ov.on_palette = -> { hops += 1; nil }
    h = OverlayHarness.new(ov)
    # :stay, because the closure itself closes this modal and raises the palette — the
    # shell must not run a second dismissal on top of what the closure just opened.
    h.press(Termisu::Input::Key::LowerP, ctrl: true).should eq(:open)
    hops.should eq(1)
    h.commits.should eq(0)
  end

  it "a click on a row selects AND opens it; inside-but-not-a-row stays; outside dismisses" do
    ov = NotificationsOverlay.new(store("a", "b", "c"))
    picked = [] of String
    h = OverlayHarness.new(ov)
    h.on_commit do
      picked << ov.selected_note.not_nil!.message
      true
    end
    # Rows start at box.y + 2; the third row is the oldest note ("a").
    h.click_in_box(3, 4).should eq(:closed)
    picked.should eq(["a"])

    # The card's title row holds no note — a click there must not commit or close.
    inside = OverlayHarness.new(NotificationsOverlay.new(store("a")))
    inside.click_in_box(3, 0).should eq(:open)
    inside.commits.should eq(0)

    away = OverlayHarness.new(NotificationsOverlay.new(store("a")))
    away.click(0, 0).should eq(:closed)
    away.commits.should eq(0)
  end

  it "the wheel moves the selection (base handle_wheel delegates to move)" do
    ov = NotificationsOverlay.new(store("a", "b", "c"))
    OverlayHarness.new(ov).wheel(2)
    ov.selected_note.not_nil!.message.should eq("a") # newest-first: c, b, a
  end

  it "dismisses (never opens) a click when the window is too small to draw the card" do
    # The overlay_box → nil path. OverlayHarness::DEFAULT_AREA is the whole screen, so this
    # path is unreachable through the default — pass an area that actually forces it. The
    # pre-seam shell closed the center here (`return @overlay = None if box.nil?`), so the
    # override must report :cancel, NOT the :commit that would fire a jump with no card.
    tiny = Gori::Tui::Rect.new(0, 0, 29, 6)
    ov = NotificationsOverlay.new(store("a"))
    ov.overlay_box(tiny).should be_nil
    ov.handle_click(tiny, 5, 3).should eq(:cancel)
    h = OverlayHarness.new(ov, area: tiny)
    h.click(5, 3).should eq(:closed)
    h.commits.should eq(0)
    h.rendered?("notifications need").should be_true
  end

  it "still hit-tests rows in the rect the shell actually passes (layout.body)" do
    # Production hands an overlay `layout.body` — 6 rows shorter and offset from the screen.
    body = Gori::Tui::Rect.new(2, 4, 76, 18)
    ov = NotificationsOverlay.new(store("a", "b", "c"))
    picked = [] of String
    h = OverlayHarness.new(ov, area: body)
    h.on_commit do
      picked << ov.selected_note.not_nil!.message
      true
    end
    # Row 2, NOT row 0: the overlay opens on row 0, so clicking it would assert an end state
    # identical to the no-op path and would still pass with set_selected deleted.
    h.click_in_box(3, 4).should eq(:closed)
    picked.should eq(["a"]) # newest-first (c, b, a), so row 2 is the oldest note
  end

  it "keeps the cursor on the note being read when a drain pushes a new one" do
    # THE LOST UPDATE. This overlay holds no snapshot — `notes` re-derives `@store.all`
    # (newest-first) on every call — while the cursor was a bare Int32. Any background
    # completion that reaches a controller drain (a Probe issue, an OAST callback, a
    # fuzz/miner/discover Done) becomes index 0 and shifts everything by +1, so the ↵ the
    # operator presses against the frame they were reading jumps to the NEIGHBOUR.
    # OastController#drain_events guards the identical shape by capturing {session_id, uid}
    # and re-anchoring @cb_sel; a Note's `id` is that stable key here (never recycled —
    # `clear` does not reset @next_id).
    s = store("a", "b", "c") # newest-first: c, b, a
    ov = NotificationsOverlay.new(s)
    h = OverlayHarness.new(ov)
    h.press(Termisu::Input::Key::Down).should eq(:open)
    ov.selected_note.not_nil!.message.should eq("b")

    s.push(:success, "Probe: issue on GET /x") # a drain lands mid-read
    ov.selected_note.not_nil!.message.should eq("b")

    # The highlight has to move with it, or the frame disagrees with what ↵ will do.
    box = h.box.not_nil!
    h.render.row(box.y + 2 + 2).should contain("▎") # list is now [Probe…, c, b, a]
    h.render.row(box.y + 2 + 2).should contain("b")

    jumped = [] of String
    h.on_commit do
      jumped << ov.selected_note.not_nil!.message
      true
    end
    h.press(Termisu::Input::Key::Enter).should eq(:closed)
    jumped.should eq(["b"])
  end

  it "anchors from the moment it opens, before the operator has moved at all" do
    # The unmoved-cursor case is the same bug: the center opens on the newest note, a drain
    # prepends, and ↵ opens something the operator never saw. The Runner builds a fresh
    # overlay per open (Runner#open_notifications), so `initialize` IS the open.
    s = store("a")
    ov = NotificationsOverlay.new(s)
    s.push(:warn, "OAST: callback for s1")
    ov.selected_note.not_nil!.message.should eq("a")
  end

  it "falls back to the clamped index when the anchored note is gone" do
    # `clear` and the retention trim can retire the anchor. OastController's re-anchor is a
    # no-op when the key no longer resolves; the same choice here keeps the cursor roughly
    # where it was rather than snapping to the top of a list the operator did not touch.
    s = store("a", "b", "c")
    ov = NotificationsOverlay.new(s)
    ov.move(2) # → "a", the oldest
    ov.selected_note.not_nil!.message.should eq("a")
    s.clear
    s.push(:info, "fresh")
    ov.selected_note.not_nil!.message.should eq("fresh") # clamped, never an index error
  end

  it "anchors the cursor on a named note, for the card that hands the operator back" do
    # The detail card (#1090) reopens the centre when it closes, and "back" has to mean the
    # row it was opened from. A fresh overlay anchors to `latest`, so without this the
    # operator lands on whatever drained while they were reading.
    s = store("a", "b", "c") # newest-first: c, b, a
    target = s.all.last      # "a", the oldest
    ov = NotificationsOverlay.new(s)
    ov.anchor_to(target.id)
    ov.selected_note.not_nil!.message.should eq("a")

    s.push(:success, "Probe: issue on GET /x") # a drain lands while the card was up
    ov.selected_note.not_nil!.message.should eq("a")

    # A note that aged out of the ring leaves the cursor where it was, never raising.
    ov.anchor_to(target.id + 9_999)
    ov.selected_note.not_nil!.message.should eq("a")
  end

  it "clamps the selection on an empty store instead of raising" do
    h = OverlayHarness.new(NotificationsOverlay.new(Notifications.new))
    h.press(Termisu::Input::Key::Down).should eq(:open)
    h.overlay.as(NotificationsOverlay).selected_note.should be_nil
    h.rendered?("No notifications yet").should be_true
    h.rendered?("Esc   Close").should be_true
  end
end

# `c` clears the whole store, so it must not fire on a modified chord. This is not
# hypothetical tidiness: `Event::Key#char` is `@char || key.to_char`, so ^C reports 'c', and
# the branch was reachable-by-accident-only — the shell used to claim ^C for the quit-arm
# before any overlay saw a key. Once the quit-arm learned to yield while a modal is up (so ^D
# could reach the Fuzzer payload-set editor), ^C started reaching this overlay, where it
# erased every notification instead of arming quit. Pinned so the guard cannot be dropped as
# redundant on the strength of a Runner invariant that already changed once.
describe "NotificationsOverlay clear guard" do
  it "clears on a bare c but never on ^C or ⌥C" do
    store = Gori::Tui::Notifications.new
    store.push(:info, "first")
    store.push(:info, "second")

    ov = Gori::Tui::NotificationsOverlay.new(store)
    ctrl_c = Termisu::Event::Key.new(Termisu::Input::Key::LowerC, Termisu::Input::Modifier::Ctrl)
    alt_c = Termisu::Event::Key.new(Termisu::Input::Key::LowerC, Termisu::Input::Modifier::Alt)

    # The chord an operator presses to leave must not destroy their evidence.
    ov.handle_key(ctrl_c).should eq(:stay)
    store.all.size.should eq(2)
    ov.handle_key(alt_c).should eq(:stay)
    store.all.size.should eq(2)

    # The advertised mnemonic still works — the hint says "c clear".
    ov.footer_text.should contain("c:Clear")
    ov.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerC)).should eq(:stay)
    store.all.size.should eq(0)
  end
end

describe "a notification with nowhere to jump" do
  it "opens as a card, and its row says so" do
    # Its one line is clipped to the ring's width. ↵ used to close the card and open nothing,
    # so the rest of the sentence could only be read by copying it out.
    store = Notifications.new
    note = store.push(:warn, "network: no gori upstream proxy is set, so the environment's proxy carries every request")
    note.opens_card?.should be_true
    OverlayHarness.new(NotificationsOverlay.new(store)).rendered?("›").should be_true
  end

  it "lets v or Space inspect a clipped goto notification without losing ↵ jump" do
    store = Notifications.new
    store.push(:error, "oast: registration failed with a long remedy that clips at 60 cols",
      goto: Gori::Tui::Jobs::Goto.new(:oast))
    ov = NotificationsOverlay.new(store)
    ov.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerV, char: 'v')).should eq(:commit)
    ov.inspect_requested?.should be_true
    ov.handle_key(Termisu::Event::Key.new(Termisu::Input::Key::Enter)).should eq(:commit)
    ov.inspect_requested?.should be_false
  end
end

describe "Notification pages" do
  it "offers the current page key to return from empty alerts and jobs" do
    ov = NotificationsOverlay.new(store("notice"), Jobs.new)
    h = OverlayHarness.new(ov)
    h.press(Termisu::Input::Key::LowerE, 'e')
    h.rendered?("No warnings or errors").should be_true
    h.rendered?(" e   All notifications").should be_true
    h.press(Termisu::Input::Key::LowerE, 'e')
    h.rendered?("notice").should be_true
    h.press(Termisu::Input::Key::LowerJ, 'j')
    h.rendered?("No recent jobs").should be_true
    h.rendered?(" j   All notifications").should be_true
    h.press(Termisu::Input::Key::LowerJ, 'j')
    h.rendered?("notice").should be_true
  end

  it "filters alerts, supports End and protects the entire ring against filtered clear" do
    s = store("first")
    s.push(:warn, "check")
    s.push(:success, "saved")
    s.push(:error, "refused")
    ov = NotificationsOverlay.new(s)
    h = OverlayHarness.new(ov)
    h.press(Termisu::Input::Key::LowerE, 'e')
    ov.notes.map(&.message).should eq(["refused", "check"])
    h.press(Termisu::Input::Key::End)
    ov.selected_note.try(&.message).should eq("check")
    h.press(Termisu::Input::Key::LowerC, 'c')
    h.press(Termisu::Input::Key::LowerE, 'e')
    ov.notes.size.should eq(4)
  end

  it "tracks live progress by job id without modifying notifications" do
    s = store("notice")
    jobs = Jobs.new
    id = jobs.start(:import, "first")
    ov = NotificationsOverlay.new(s, jobs)
    h = OverlayHarness.new(ov)
    h.press(Termisu::Input::Key::LowerJ, 'j')
    jobs.progress(id, 2, 7)
    jobs.pause(id, true)
    jobs.start(:import, "second")
    h.rendered?("paused 2/7").should be_true
    h.rendered?("●").should be_false
    h.rendered?(" new").should be_false
    h.rendered?("Last read").should be_false
    jobs.finish(id, :error, "read failed")
    ov.selected_note.try(&.detail).should eq("first\nread failed")
    ov.selected_note.try(&.level).should eq(:error)
    ov.selected_note.try(&.goto).should be_nil
    h.press(Termisu::Input::Key::LowerC, 'c')
    s.unread.should eq(1)
    h.press(Termisu::Input::Key::LowerJ, 'j')
    ov.selected_note.try(&.message).should eq("notice")
  end
end

describe "Notification retention under sustained use" do
  it "retains a bounded ring and pages to surviving items after 50,000 events" do
    s = Notifications.new
    ov = NotificationsOverlay.new(s)
    50_000.times { |i| s.push(:info, "record #{i}") }
    ov.entry_count.should eq(Gori::Settings.notify_retention)
    ov.selected_note.try(&.message).should eq("record 49999")
    h = OverlayHarness.new(ov)
    h.press(Termisu::Input::Key::End)
    ov.selected_note.try(&.message).should eq("record #{50_000 - Gori::Settings.notify_retention}")
    h.press(Termisu::Input::Key::Home)
    ov.selected_note.try(&.message).should eq("record 49999")
  end
end

describe Gori::Tui::NotificationsOverlay do
  it "tracks only live alerts in reverse arrival order without modifying the ring" do
    ring = Notifications.new
    first = ring.push(:warn, "first")
    view = NotificationsOverlay.new(ring, page: NotificationsOverlay::Page::Alerts)
    middle = ring.push(:info, "middle")
    last = ring.push(:error, "last")
    view.notes.should eq([last, first])
    ring.all.should eq([last, middle, first])
    ring.clear
    view.notes.should be_empty
  end
end

describe Gori::Tui::NotificationsOverlay do
  it "builds the selected job from the current progress after live reordering" do
    jobs = Jobs.new
    a = jobs.start(:book, "first")
    jobs.start(:book, "second")
    view = NotificationsOverlay.new(Notifications.new, jobs, NotificationsOverlay::Page::Jobs)
    view.set_selected(1)
    jobs.progress(a, 3, 9, "third")
    jobs.start(:book, "new")
    selected = view.selected_note.not_nil!
    selected.id.should eq(a)
    selected.message.should eq("running 3/9 · book #1")
    selected.detail.should eq("first\nthird")
    jobs.finish(a, :done, "complete")
    view.selected_note.not_nil!.detail.should eq("first\ncomplete")
    selected.detail.should eq("first\nthird")
    view.notes.map(&.id).should eq([3, 2, 1])
  end

  it "reports current page counts without keeping an old list alive" do
    ring = Notifications.new
    all = NotificationsOverlay.new(ring)
    alerts = NotificationsOverlay.new(ring, page: NotificationsOverlay::Page::Alerts)
    missing = NotificationsOverlay.new(ring, page: NotificationsOverlay::Page::Jobs)
    ring.push(:success, "ready")
    ring.push(:warn, "slow")
    ring.push(:error, "late")
    all.entry_count.should eq(3)
    alerts.entry_count.should eq(2)
    alerts.notes.map(&.message).should eq(["late", "slow"])
    missing.entry_count.should eq(0)
    missing.selected_note.should be_nil
    ring.clear
    all.entry_count.should eq(0)
    alerts.entry_count.should eq(0)
  end
end

describe "live notification order" do
  it "keeps a returned list independent while navigating current notes after retention" do
    ring = Notifications.new
    ring.push(:info, "older")
    ring.push(:info, "latest")
    view = NotificationsOverlay.new(ring)
    copy = view.notes
    ring.push(:info, "new")
    copy.map(&.message).should eq(["latest", "older"])
    copy.clear
    view.selected_note.not_nil!.message.should eq("latest")
    view.move(1)
    view.selected_note.not_nil!.message.should eq("older")
    Gori::Settings.notify_retention.times { |i| ring.push(:info, "entry #{i}") }
    view.notes.map(&.id).should eq(ring.all.map(&.id))
    view.set_selected(0)
    view.selected_note.should eq(ring.latest)
    view.finish_reading
    ring.unread.should eq(Gori::Settings.notify_retention)
    ring.clear
    view.selected_note.should be_nil
  end
end

describe "live alert rows" do
  it "keeps the selected warning and its current state when another alert arrives" do
    ring = Notifications.new
    older = ring.push(:warn, "older", question_id: 91_i64)
    ring.push(:info, "ordinary")
    alerts = NotificationsOverlay.new(ring, page: NotificationsOverlay::Page::Alerts)
    newer = ring.push(:error, "newer")
    alerts.finish_reading
    older.question_state = :answered
    alerts.selected_note.should eq(older)
    alerts.selected_note.not_nil!.question_state.should eq(:answered)
    older.read.should be_true
    newer.read.should be_false
    alerts.move(-1)
    alerts.selected_note.should eq(newer)
  end

  it "counts warnings and errors before and after opening the alerts page" do
    ring = Notifications.new
    ring.alert_count.should eq(0)
    ring.push(:success, "ready")
    ring.push(:warn, "note")
    ring.alert_count.should eq(1)
    alerts = NotificationsOverlay.new(ring, page: NotificationsOverlay::Page::Alerts)
    ring.push(:error, "late")
    ring.push(:info, "other")
    alerts.entry_count.should eq(2)
    ring.clear
    alerts.entry_count.should eq(0)
    alerts.selected_note.should be_nil
    item = ring.push(:warn, "fresh")
    alerts.selected_note.should eq(item)
    alerts.entry_count.should eq(1)
  end

  it "returns detached alert arrays even while two views share current notes" do
    ring = Notifications.new
    a = ring.push(:error, "a")
    b = ring.push(:warn, "b")
    before = ring.alerts
    first = NotificationsOverlay.new(ring, page: NotificationsOverlay::Page::Alerts)
    second = NotificationsOverlay.new(ring, page: NotificationsOverlay::Page::Alerts)
    saved = second.notes
    first.notes.clear
    ring.alerts.reverse!
    latest = ring.push(:error, "c")
    before.should eq([b, a])
    saved.should eq([b, a])
    first.notes.should eq([latest, b, a])
    second.selected_note.should eq(b)
    ring.clear
    saved.should eq([b, a])
    first.notes.should be_empty
  end

  it "removes all expired alert rows after a live retention decrease" do
    previous = Gori::Settings.notify_retention
    begin
      Gori::Settings.notify_retention = 6
      ring = Notifications.new
      alerts = NotificationsOverlay.new(ring, page: NotificationsOverlay::Page::Alerts)
      first = ring.push(:warn, "first")
      ring.push(:info, "a")
      ring.push(:error, "second")
      ring.push(:success, "b")
      last = ring.push(:warn, "third")
      alerts.anchor_to(first.id)
      Gori::Settings.notify_retention = 2
      ring.push(:info, "c")
      alerts.notes.should eq([last])
      alerts.selected_note.should eq(last)
      alerts.entry_count.should eq(1)
      ring.push(:info, "d")
      alerts.selected_note.should be_nil
      alerts.entry_count.should eq(0)
      newest = ring.push(:error, "fourth")
      alerts.notes.should eq([newest])
    ensure
      Gori::Settings.notify_retention = previous
    end
  end
end

describe "leaving the alerts page" do
  it "rebuilds from subsequent arrivals and keeps the original read boundary" do
    ring = Notifications.new
    old = ring.push(:error, "first")
    left = NotificationsOverlay.new(ring, page: NotificationsOverlay::Page::Alerts)
    second = NotificationsOverlay.new(ring, page: NotificationsOverlay::Page::Alerts)
    pending = ring.push(:warn, "next")
    left.finish_reading
    ring.push(:info, "other")
    last = ring.push(:error, "last")
    second.selected_note.should eq(old)
    second.notes.should eq([last, pending, old])
    old.read.should be_true
    pending.read.should be_false
    last.read.should be_false
    reopened = NotificationsOverlay.new(ring, page: NotificationsOverlay::Page::Alerts)
    reopened.selected_note.should eq(last)
    reopened.entry_count.should eq(3)
  end
end

describe Gori::Tui::NotificationsOverlay do
  it "keeps independently linked question and event fields on a notification" do
    ring = Notifications.new
    target = Jobs::Goto.new(:book, 64_i64)
    note = ring.push(:warn, "book", target, source: "agent:reader", addressed: true,
      detail: "page", question_id: 19_i64, event_id: 24_i64)
    note.goto.should eq(target)
    note.level.should eq(:warn)
    note.source.should eq("agent:reader")
    note.detail.should eq("page")
    note.addressed?.should be_true
    note.event_id.should eq(24)
    note.question_id.should eq(19)
    note.question_open?.should be_true
    ring.mark_all_read
    note.read.should be_true
    note.question_state = :answered
    note.question_open?.should be_false
  end

  it "validates the selected row after a new alert and a change in job order" do
    ring = Notifications.new
    first = ring.push(:warn, "one")
    ring.push(:info, "two")
    other = ring.push(:error, "three")
    alerts = NotificationsOverlay.new(ring, page: NotificationsOverlay::Page::Alerts)
    alerts.set_selected(1)
    alerts.selected_note.should eq(first)
    ring.push(:warn, "four")
    alerts.selected_note.should eq(first)
    alerts.move(-1)
    alerts.selected_note.should eq(other)
    alerts.anchor_to(first.id + 1)
    alerts.selected_note.should eq(other)

    jobs = Jobs.new
    jobs.start(:book, "one")
    second = jobs.start(:book, "two")
    jobs.start(:book, "three")
    view = NotificationsOverlay.new(ring, jobs, NotificationsOverlay::Page::Jobs)
    view.set_selected(1)
    jobs.finish(second, :done)
    view.selected_note.try(&.id).should eq(second)
    view.move(-1)
    view.selected_note.try(&.id).should eq(1)
  end

  it "restores retained ids and ignores expired and out of range ids after clear" do
    previous = Gori::Settings.notify_retention
    begin
      Gori::Settings.notify_retention = 3
      ring = Notifications.new
      gone = ring.push(:info, "gone")
      ring.clear
      view = NotificationsOverlay.new(ring)
      view.anchor_to(gone.id)
      view.selected_note.should be_nil
      aged = ring.push(:info, "expired")
      a = ring.push(:info, "a")
      b = ring.push(:info, "b")
      c = ring.push(:info, "c")
      view.anchor_to(a.id)
      view.selected_note.should eq(a)
      [Int32::MIN, -1, 0, gone.id, aged.id, c.id + 1, Int32::MAX].each do |stale|
        view.anchor_to(stale)
        view.selected_note.should eq(a)
      end
      view.anchor_to(c.id)
      view.selected_note.should eq(c)
      view.anchor_to(b.id)
      ring.push(:info, "new")
      view.selected_note.should eq(b)
    ensure
      Gori::Settings.notify_retention = previous
    end
  end

  it "distinguishes absent, empty and multiline job descriptions in snapshots" do
    jobs = Jobs.new
    id = jobs.start(:book, "기록")
    view = NotificationsOverlay.new(Notifications.new, jobs, NotificationsOverlay::Page::Jobs)
    before = view.selected_note.not_nil!
    jobs.progress(id, 1, 2, "")
    empty = view.selected_note.not_nil!
    jobs.finish(id, :stopped, "하나\n둘")
    after = view.notes.first
    before.detail.should eq("기록")
    empty.detail.should eq("기록\n")
    after.detail.should eq("기록\n하나\n둘")
    after.level.should eq(:warn)
    after.opens_card?.should be_true
    after.source.should eq("jobs")
  end
end

describe "live notification selection" do
  it "counts edits to retained notes and ignores edits to discarded ones" do
    ring = store("first", "middle", "last")
    saved = ring.all
    ring.mark_all_read
    saved[1].read = false
    ring.unread.should eq(1)
    saved.first.read = false
    ring.unread.should eq(2)
    saved[1].read = true
    ring.unread.should eq(1)
    ring.clear
    saved.last.read = false
    ring.unread.should eq(0)
  end

  it "moves relative to the live row and clamps after a retention drop" do
    previous = Gori::Settings.notify_retention
    begin
      Gori::Settings.notify_retention = 5
      ring = store("one", "two", "three")
      view = NotificationsOverlay.new(ring)
      view.anchor_to(ring.all[1].id)
      ring.push(:info, "four")
      view.move(-1)
      view.selected_note.try(&.message).should eq("three")
      Gori::Settings.notify_retention = 2
      last = ring.push(:info, "five")
      view.selected_note.try(&.message).should eq("four")
      view.move(-1)
      view.selected_note.should eq(last)
      ring.clear
      view.move(1)
      view.selected_note.should be_nil
    ensure
      Gori::Settings.notify_retention = previous
    end
  end

  it "uses the saved job row after the selected job is pruned" do
    jobs = Jobs.new
    id = jobs.start(:book, "old")
    jobs.finish(id, :done)
    jobs.start(:book, "running")
    view = NotificationsOverlay.new(Notifications.new, jobs, NotificationsOverlay::Page::Jobs)
    view.set_selected(1)
    view.selected_note.try(&.id).should eq(id)
    (Jobs::CAP - 1).times { |i| jobs.start(:book, "more #{i}") }
    jobs.size.should eq(Jobs::CAP)
    view.selected_note.try(&.id).should eq(jobs.overview[1].id)
    view.move(-1)
    view.selected_note.try(&.id).should eq(jobs.overview.first.id)
  end
end

describe "notification read boundaries" do
  it "counts both ends of odd and even retained lists after individual changes" do
    ring = Notifications.new
    ring.unread.should eq(0)
    17.times do |i|
      ring.push(:info, "entry #{i}").read = i.even?
      ring.unread.should eq((i + 1) // 2)
      ring.all.last.read = false
      ring.unread.should eq((i + 1) // 2 + 1)
      ring.all.last.read = true
    end
    ring.mark_all_read
    ring.unread.should eq(0)
    ring.clear
    ring.push(:info, "single")
    ring.unread.should eq(1)
  end

  it "distinguishes the leading unread run from a full count and tracks live edits" do
    ring = Notifications.new
    ring.newest_first.leading_unread.should eq(0)
    older = ring.push(:error, "earlier")
    ring.push(:info, "in between")
    warning = ring.push(:warn, "warning")
    newest = ring.push(:info, "last")
    all = ring.newest_first
    alerts = ring.newest_alerts
    all.leading_unread.should eq(4)
    alerts.leading_unread.should eq(2)
    warning.read = true
    all.leading_unread.should eq(1)
    alerts.leading_unread.should eq(0)
    ring.unread.should eq(3)
    warning.read = false
    older.read = true
    all.leading_unread.should eq(3)
    alerts.leading_unread.should eq(1)
    newest.read = true
    all.leading_unread.should eq(0)
    alerts.leading_unread.should eq(1)
  end

  it "marks only the retained part of an earlier visit after pruning or clearing" do
    previous = Gori::Settings.notify_retention
    begin
      Gori::Settings.notify_retention = 3
      ring = Notifications.new
      expired = ring.push(:info, "gone")
      first = ring.push(:info, "first")
      through = ring.push(:warn, "through")
      future = ring.push(:info, "later")
      ring.mark_read_through(Int32::MIN)
      ring.mark_read_through(expired.id)
      ring.unread.should eq(3)
      ring.mark_read_through(through.id)
      first.read.should be_true
      through.read.should be_true
      future.read.should be_false
      expired.read.should be_false
      ring.clear
      ring.mark_read_through(Int32::MAX)
      ring.push(:info, "new")
      ring.mark_read_through(future.id)
      ring.unread.should eq(1)
      ring.mark_read_through(Int32::MAX)
      ring.unread.should eq(0)
    ensure
      Gori::Settings.notify_retention = previous
    end
  end
end

describe "moving through filtered notifications" do
  it "recovers a deep alert after multiple new arrivals and a filter rebuild" do
    ring = Notifications.new
    45.times { |i| ring.push(i.even? ? :warn : :info, "entry #{i}") }
    view = NotificationsOverlay.new(ring, page: NotificationsOverlay::Page::Alerts)
    view.set_selected(13)
    chosen = ring.alerts[13]
    above = ring.alerts[12]
    4.times { |i| ring.push(:error, "alert #{i}") }
    ring.release_alerts
    ring.push(:info, "quiet")
    view.selected_note.should eq(chosen)
    view.move(-1)
    view.selected_note.should eq(above)
    view.move(1)
    view.selected_note.should eq(chosen)
  end

  it "restores a filtered id across gaps and ignores missing targets" do
    ring = Notifications.new
    view = NotificationsOverlay.new(ring, page: NotificationsOverlay::Page::Alerts)
    view.anchor_to(Int32::MIN)
    view.selected_note.should be_nil
    old = ring.push(:warn, "old")
    gap = ring.push(:info, "gap")
    newest = ring.push(:error, "new")
    view.anchor_to(old.id)
    [Int32::MAX, gap.id, 0, Int32::MIN].each do |id|
      view.anchor_to(id)
      view.selected_note.should eq(old)
    end
    view.anchor_to(newest.id)
    view.selected_note.should eq(newest)
    ring.clear
    view.move(-1)
    view.selected_note.should be_nil
  end

  it "clamps a vanished last alert to the remaining row and handles a missing jobs store" do
    ring = Notifications.new
    ring.push(:warn, "first")
    ring.push(:error, "last")
    view = NotificationsOverlay.new(ring, page: NotificationsOverlay::Page::Alerts)
    view.set_selected(Int32::MAX)
    ring.clear
    current = ring.push(:error, "current")
    view.selected_note.should eq(current)
    jobs = NotificationsOverlay.new(ring, page: NotificationsOverlay::Page::Jobs)
    jobs.set_selected(Int32::MAX)
    jobs.move(-1)
    jobs.anchor_to(current.id)
    jobs.selected_note.should be_nil
  end
end
