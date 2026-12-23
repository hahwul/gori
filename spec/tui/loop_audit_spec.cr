require "../support/tui_probes"
require "../spec_helper"
require "../support/tui_contract"
require "../support/fake_host"
require "../support/fake_context"
require "../support/memory_backend"
require "file_utils"
require "../../src/gori/tui/controllers/history_controller"
require "../../src/gori/tui/controllers/issues_controller"
require "../../src/gori/tui/controllers/repeater_controller"
require "../../src/gori/tui/link_picker"
require "../../src/gori/tui/choice_picker"
require "../../src/gori/tui/confirm_dialog"
require "../../src/gori/tui/export_overlay"

include Gori::Tui

# What a measured walk through the core loop (History → Repeater → Link → Issue → export)
# found wrong, one example per finding, each pinned on the thing the operator actually reads
# or presses.
#
# Most of them are hints. A strip is the only teacher gori has for a key that has no button,
# and every one of these was a key that worked from a pane whose strip did not name it, or a
# token that named an act other than the one ↵ was about to perform. The rest are a verb that
# filled a tab without going there, and a refusal that named no way forward. They are grouped
# by finding id so the walk that found them and the example that holds them shut can be read
# together.
#
# Two of the findings live in `Runner`, which owns a terminal and appears nowhere under spec/,
# so they are read from source the way spec/tui/digit_family_spec.cr reads the dispatch order.

# History keeps the drill-in's OPEN state in the shell, so the controller has to be told.
private class DetailHost < FakeHost
  property tab : Symbol = :history

  def overlay : Symbol
    :detail
  end

  def active_tab : Symbol
    @tab
  end
end

describe "the core-loop hints" do
  describe "F6 — the History DETAIL strip names the key that leaves for the Repeater" do
    it "says `^R repeater` at BOTH detail levels, where it has always worked" do
      TuiContract.with_session("hint-f6") do |session|
        host = DetailHost.new(session)
        ctl = HistoryController.new(host)

        # Body level: the caret is in a pane, and `^R` falls through every arm of
        # `handle_detail_body_key` to the keymap.
        ctl.view.set_detail_focus(:body)
        ctl.footer_text.should contain("Ctrl+R:Repeater")

        # Strip level: the chip ladder declines every ctrl chord, so the same key fires.
        ctl.view.set_detail_focus(:strip)
        ctl.footer_text.should contain("Ctrl+R:Repeater")
      end
    end
  end

  describe "F7 — the Issues list strip names the key the triage loop ends on" do
    it "says `⇧E export`, and leaves `⇧X clear` to the space menu" do
      TuiContract.with_session("hint-f7") do |session|
        store = session.store
        store.insert_issue("one", Gori::Store::Severity::High, "h.test", nil)
        store.flush
        host = TuiContract::Host.new(session)
        host.tab = :issues
        ctl = IssuesController.new(host)
        ctl.view.reload(store)
        hint = ctl.footer_text
        hint.should contain("Shift+E:Export")
        hint.should_not contain(":Clear")
      end
    end

    # With nothing in the list `↵ open` and `⇧E export` have nothing to act on; the card's
    # one action is what the strip names.
    it "names only New while the list is empty" do
      TuiContract.with_session("hint-f7-empty") do |session|
        host = TuiContract::Host.new(session)
        host.tab = :issues
        ctl = IssuesController.new(host)
        hint = ctl.footer_text
        hint.should contain("n:New")
        hint.should_not contain(":Open")
        hint.should_not contain(":Export")
      end
    end

    it "keeps ⇧X named in the MARKS state, where `clear ALL` is the word that disambiguates" do
      TuiContract.with_session("hint-f7-marks") do |session|
        store = session.store
        store.insert_issue("one", Gori::Store::Severity::High, "h.test", nil)
        store.flush
        host = TuiContract::Host.new(session)
        host.tab = :issues
        ctl = IssuesController.new(host)
        ctl.view.reload(store)
        ctl.view.toggle_mark
        ctl.view.mark_count.should be > 0
        ctl.footer_text.should contain("Shift+X:Clear ALL")
      end
    end
  end

  describe "F9 — the Repeater arrival hint names the digit key that lands" do
    it "advertises ⇧1-9, the primary, and never the ^1-9 alias" do
      TuiContract.with_session("hint-f9") do |session|
        host = TuiContract::Host.new(session)
        host.tab = :repeater
        ctl = RepeaterController.new(host)
        ctl.repeater_new
        arrival = host.statuses.last
        arrival.should contain("⇧1-9 switch")
        arrival.should_not contain("^1-9")
      end
    end
  end

  describe "F3 — the EDITOR strip leads with the way out" do
    it "puts `esc read` and `↹ text` first, where a 132-column cut cannot reach them" do
      TuiContract.with_session("hint-f3") do |session|
        host = TuiContract::Host.new(session)
        host.tab = :repeater
        ctl = RepeaterController.new(host)
        ctl.repeater_new
        v = ctl.current_view.not_nil!
        v.focus_pane(:request)
        v.enter_request_insert!
        hint = ctl.footer_text
        hint.should start_with("Esc:Read  Tab:Text  ")
        # …and the tokens that take the `…` are the ones about editing, which is what the
        # hand is already doing.
        hint.index("Esc:Read").not_nil!.should be < hint.index("Ctrl+Y:Copy").not_nil!
      end
    end
  end

  describe "F4 — the badge names the pane the keys are landing in" do
    it "reads `RESPONSE` / `REQUEST` / `TARGET` off the Repeater's restored focus" do
      TuiContract.with_session("hint-f4") do |session|
        host = TuiContract::Host.new(session)
        host.tab = :repeater
        ctl = RepeaterController.new(host)
        ctl.repeater_new
        v = ctl.current_view.not_nil!
        v.focus_pane(:response)
        ctl.body_pane_label.should eq("RESPONSE")
        v.focus_pane(:target)
        ctl.body_pane_label.should eq("TARGET")
      end
    end

    it "is nil on a one-body tab, which keeps the bare badge" do
      TuiContract.with_session("hint-f4-plain") do |session|
        host = TuiContract::Host.new(session)
        host.tab = :issues
        IssuesController.new(host).body_pane_label.should be_nil
      end
    end
  end

  describe "F12 — LINK TO says why a freeze is not on offer" do
    rows = [LinkPicker::Row.new(Gori::Store::LinkOwnerKind::Issue, 7_i64, "#7 [high] SQLi", "SQLi", "")]

    it "names the refusal on an issue row when nothing can be frozen" do
      lp = LinkPicker.new(rows, freezable: false,
        freeze_refusal: "repeater #3 has never been sent — send it first, then freeze the exchange")
      lp.set_selected(lp.create_rows) # the existing issue
      lp.enter_action.should start_with("link — nothing to freeze: repeater #3 has never been sent")
      lp.footer_text.should contain("nothing to freeze")
    end

    it "says nothing extra when the freeze IS on offer" do
      lp = LinkPicker.new(rows, freezable: true)
      lp.set_selected(lp.create_rows)
      lp.enter_action.should eq("link & freeze")
    end

    it "stays quiet on a NOTE row, which was never a freeze candidate" do
      note = [LinkPicker::Row.new(Gori::Store::LinkOwnerKind::Note, 2_i64, "2:Auth notes", "Auth notes", "")]
      lp = LinkPicker.new(note, freezable: false, freeze_refusal: "the send failed")
      lp.set_selected(lp.create_rows)
      lp.enter_action.should eq("link")
    end
  end

  describe "F16 — LINK TO opens where the common act is" do
    rows = [LinkPicker::Row.new(Gori::Store::LinkOwnerKind::Issue, 7_i64, "#7 [high] SQLi", "SQLi", "")]

    it "lands on `+ New issue…` for a ref nobody has filed against yet" do
      lp = LinkPicker.new(rows, linked: false)
      lp.selected.should eq(0)
      lp.selected_create.should eq(Gori::Store::LinkOwnerKind::Issue)
    end

    it "lands on the first existing owner once the ref has links" do
      lp = LinkPicker.new(rows, linked: true)
      lp.selected.should eq(lp.create_rows)
      lp.selected_row.try(&.id).should eq(7_i64)
    end
  end

  describe "F19 — an issue filed by hand OPENS, and says how to get back" do
    runner_src = File.read(File.join(__DIR__, "..", "..", "src", "gori", "tui", "runner.cr"))

    it "names the origin tab the way the bar spells it" do
      Runner.filing_origin_label(:history).should eq("History")
      Runner.filing_origin_label(:repeater).should eq("Repeater")
      Runner.filing_return_hint(Runner.filing_origin_label(:history))
        .should eq(" · esc returns to History")
    end

    it "restores the History drill-in, not just the tab" do
      origin = Runner::FilingOrigin.new(21_i64, :history, :body, true, "History")
      Runner.filing_return_state(origin).should eq({:history, :body, Gori::Tui::OverlayKind::Detail})
    end

    it "restores a plain tab with no overlay" do
      origin = Runner::FilingOrigin.new(21_i64, :repeater, :body, false, "Repeater")
      Runner.filing_return_state(origin).should eq({:repeater, :body, Gori::Tui::OverlayKind::None})
    end

    # `Runner.new` owns a terminal and appears nowhere under spec/, so the wiring — which
    # branches open the issue, and where esc is claimed — is read from source, the way
    # spec/tui/digit_family_spec.cr reads the dispatch order.
    it "opens the issue on both hand-filing branches and on NEITHER batch path" do
      body = runner_src[/private def create_issue_from_form.*?\n    end/m].not_nil!
      body.scan(/open_filed_issue\(new_id\)/).size.should eq(2) # the link_ref path and the plain one
      stay = body[/elsif form\.stay_on_create\?.*?\n        else/m].not_nil!
      stay.should_not contain("open_filed_issue"), "the retest sweep is moved off its list"
    end

    it "promises nothing when the issue was filed FROM the Issues tab" do
      body = runner_src[/private def open_filed_issue.*?\n    end/m].not_nil!
      body.should contain(%(return "" if origin_tab == :issues))
    end

    it "claims esc for the return BEFORE the detail's own esc" do
      claim = runner_src.lines.index(&.includes?("return if return_to_filing_origin"))
      detail = runner_src.lines.index(&.includes?("return if issues_controller.handle_detail_key(ev)"))
      claim.should_not be_nil
      detail.should_not be_nil
      claim.not_nil!.should be < detail.not_nil!
    end

    it "spends the origin on one press, and only for the issue it was recorded for" do
      body = runner_src[/private def return_to_filing_origin.*?\n    end/m].not_nil!
      body.should contain("detail_issue.try(&.id) == origin.issue_id")
      body.should contain("@filing_origin = nil")
    end

    # The esc that saves a note on the just-filed issue was taken for the way back, and the
    # note was dropped. The gate sits in the one-shot itself, BEFORE the origin is spent.
    it "fires only for the esc that would have closed the detail, never NOTES' own" do
      body = runner_src[/private def return_to_filing_origin.*?\n    end/m].not_nil!
      gate = body.index("esc_closes_detail?")
      spend = body.index("@filing_origin = nil")
      gate.should_not be_nil
      gate.not_nil!.should be < spend.not_nil!
      # And only for the opening that filed it: reopened from the list later, esc is ordinary.
      opening = body.index("detail_opens == origin.opened")
      opening.should_not be_nil
      opening.not_nil!.should be < spend.not_nil!
      runner_src.should contain("label, issues_controller.view.detail_opens, flow, back)")
    end

    it "leaves the open/stay question where it is still a question — a NOTE" do
      links_src = File.read(File.join(__DIR__, "..", "..", "src", "gori", "tui", "runner", "links.cr"))
      links_src.should_not contain("ISSUE CREATED")
      links_src.should contain("NOTE CREATED")
    end
  end

  describe "F13 — the confirm that remains puts its keys on the buttons" do
    it "draws `[y] open` and `[n] stay`, the letters that actually press them" do
      dlg = ConfirmDialog.new("NOTE CREATED", "note created and linked.\nOpen it now, or stay here?",
        confirm_label: "open", cancel_label: "stay", danger: false)
      backend = MemoryBackend.new(80, 20)
      screen = Screen.new(backend)
      area = Rect.new(0, 0, 80, 20)
      dlg.render(screen, area)
      backend.contains?("[y] open").should be_true
      backend.contains?("[n] stay").should be_true
    end

    it "still hit-tests the button it drew, accelerator included" do
      dlg = ConfirmDialog.new("NOTE CREATED", "note created and linked.",
        confirm_label: "open", cancel_label: "stay", danger: false)
      area = Rect.new(0, 0, 80, 20)
      box = dlg.overlay_box(area)
      confirm_rect, cancel_rect = dlg.button_rects(box)
      dlg.button_at(box, confirm_rect.x, confirm_rect.y).should eq(:confirm)
      dlg.button_at(box, cancel_rect.right - 1, cancel_rect.y).should eq(:cancel)
    end

    it "names every key in the hint, so the strip under it is answerable" do
      dlg = ConfirmDialog.new("NOTE CREATED", "note created and linked.",
        confirm_label: "open", cancel_label: "stay", danger: false)
      dlg.footer_text.should eq("←→:Choose  Enter:open  y:open  n/Esc:stay")
    end

    it "hands the status row to the card while one is up, so the keys are on the first frame" do
      runner_src = File.read(File.join(__DIR__, "..", "..", "src", "gori", "tui", "runner.cr"))
      body = runner_src[/private def status_line.*?\n    end/m].not_nil!
      body.should contain("return nil if @overlay.confirm?")
    end
  end

  describe "F2 — the Repeater pane ring wraps instead of dead-ending" do
    it "sends ↹ from RESPONSE round to TARGET, and ⇧↹ the other way" do
      TuiContract.with_session("ring-f2") do |session|
        host = TuiContract::Host.new(session)
        host.tab = :repeater
        ctl = RepeaterController.new(host)
        ctl.repeater_new
        v = ctl.current_view.not_nil!

        v.focus_pane(:response)
        v.pane_advance(1).should be_true # …and NOT false, which the shell reads as "tab bar"
        v.focus.should eq(:target)

        v.pane_advance(-1).should be_true
        v.focus.should eq(:response)
      end
    end

    it "names esc's real destination in every pane strip" do
      TuiContract.with_session("ring-f2-hint") do |session|
        host = TuiContract::Host.new(session)
        host.tab = :repeater
        ctl = RepeaterController.new(host)
        ctl.repeater_new
        v = ctl.current_view.not_nil!
        # esc is the way UP, and still says so — `sub-tabs`, because that is where
        # `handle_body_key` sends it once a session exists (the strip is drawn from the
        # first one). This read `esc tabs` and pinned a destination the key never had.
        v.focus_pane(:response)
        ctl.footer_text.should contain("Esc:Strip")
      end
    end
  end

  describe "F17 — `S Send selection to…` is listed before there is a selection" do
    reg = Gori::Verbs.registry
    send_ids = Gori::Tui::Runner::READ_SEND_VERBS

    it "is available in a read pane with nothing selected, on every tab that offers it" do
      # The gate is the pane being READABLE, not a live selection — with none, the payload is
      # the line under the cursor (the fallback `y` already takes).
      ctx = FakeExecContext.new
      ctx.selection_active = false
      send_ids.each do |id|
        reg[id]?.should_not be_nil, "#{id} is gone — F17's list rotted"
      end
      # One worked example end to end: the History detail, where the walk got stuck.
      ctx.current_tab = :history
      ctx.detail_navigable = true
      reg["detail.send-to"].available?(ctx).should be_true
      ctx.detail_navigable = false
      reg["detail.send-to"].available?(ctx).should be_false # nothing readable, nothing to send
    end

    it "names in the MENU which of the two it would send" do
      # The registered title is the selection case; the menu flips it when there is none.
      reg["detail.send-to"].title.should eq("Send selection to…")
    end
  end

  describe "F10 — `/` on the tab bar answers with the key that gets you there" do
    it "names ↵ and the verb, instead of \"nothing bound here\"" do
      line = Runner.enter_first_hint(Gori::Verb::Chord.new("/"), "Filter")
      line.should eq("‹/› — press ↵ to enter the list, then / filter")
    end

    it "counts the sub-tab strip, which is one more ↵ down" do
      Runner.enter_first_hint(Gori::Verb::Chord.new("d"), "Diff", strip: true)
        .should eq("‹d› — press ↵↵ to enter the body, then d diff")
    end

    it "names the tab's digit instead, where the bar draws one" do
      Runner.enter_first_hint(Gori::Verb::Chord.new("d"), "Diff", strip: true, digit: Gori::Verb::Chord.new("5"))
        .should eq("‹d› — press 5 to enter the body, then d diff")
    end

    it "answers a body Ctrl chord too, which the bar leaves to the body (History ^R)" do
      reg = Gori::Verbs.registry
      keymap = Gori::Verb::Keymap.build(reg)
      ctrl_r = Gori::Verb::Chord.new("r", ctrl: true)
      below = Runner.body_scope_verb(ctrl_r, Gori::Verb::Scope::Body, keymap, reg).not_nil!
      below.id.should eq("history.repeater")
      Runner.enter_first_hint(ctrl_r, below.title).should eq("‹^R› — press ↵ to enter the list, then ^R send to repeater")
      # Alt is a terminal's Meta prefix on the bar, not a body chord.
      Runner.body_scope_verb(Gori::Verb::Chord.new("r", alt: true), Gori::Verb::Scope::Body, keymap, reg).should be_nil
    end

    it "names the pane a pane-gated key is live in, since ↵ may land in another (#1295)" do
      Runner.enter_first_hint(Gori::Verb::Chord.new("p"), "Pretty bodies", strip: true, pane: :response)
        .should eq("‹p› — press ↵↵ to enter the body, then p pretty bodies in the RESPONSE pane")
      pretty = Gori::Verbs.registry["repeater.toggle-pretty"]
      Runner.gated_pane(pretty, :request).should eq(:response) # ↵ resumed into the request
      Runner.gated_pane(pretty, :response).should be_nil       # already where the key works
      Runner.gated_pane(Gori::Verbs.registry["repeater.send"], :request).should be_nil
    end

    # The one key the bar lets through (2026-11-14): refused, the query typed after it ran as
    # the bar's own keys — `/cdn` stopped the proxy on its `c`.
    it "lets the filter key through to where the tab's filter is, and no other key" do
      reg = Gori::Verbs.registry
      keymap = Gori::Verb::Keymap.build(reg)
      slash = Gori::Verb::Chord.new("/")
      pane, verb = Runner.filter_below(slash, Gori::Verb::Scope::Body, keymap, reg, strip_filter: false).not_nil!
      pane.should eq(:body)
      verb.not_nil!.intent.should eq(:filter)
      # A strip that draws a filter is one ↵ down, so it answers first.
      Runner.filter_below(slash, Gori::Verb::Scope::Fuzzer, keymap, reg, strip_filter: true).should eq({:subtabs, nil})
      # A strip verb is not a body filter: one chip, no strip filter, nothing to open.
      Runner.filter_below(slash, Gori::Verb::Scope::Fuzzer, keymap, reg, strip_filter: false).should be_nil
      # A body pane that is a text editor would type the key: directions, not a `/` in a held message.
      Runner.filter_below(slash, Gori::Verb::Scope::Intercept, keymap, reg, strip_filter: false).not_nil![0].should eq(:body)
      Runner.filter_below(slash, Gori::Verb::Scope::Intercept, keymap, reg, strip_filter: false, editor_pane: true).should be_nil
      # Every key that acts is still answered with directions.
      Runner.filter_below(Gori::Verb::Chord.new("d"), Gori::Verb::Scope::Body, keymap, reg, strip_filter: true).should be_nil
      Runner.filter_below(Gori::Verb::Chord.new("r", ctrl: true), Gori::Verb::Scope::Body, keymap, reg, strip_filter: false).should be_nil
      # `Runner` owns a terminal: the order is read from source. The filter key is handed down
      # before the refusal is composed, and never from the `0:Tabs` stop.
      src = File.read("src/gori/tui/runner.cr")
      through = src.index("if @focus == :menu && !@menu_more && (pane = filter_pane_below(chord))").not_nil!
      refusal = src.index("status(Runner.enter_first_hint(chord, below.title").not_nil!
      (through < refusal).should be_true
    end

    it "is reached only for a key the tab bar itself does not bind" do
      # The answer is a REFUSAL with directions, not a fall-through: the letter still does
      # nothing here, which is the tab bar's own decision (the filter key above is the exception).
      reg = Gori::Verbs.registry
      keymap = Gori::Verb::Keymap.build(reg)
      body = Gori::Verb::Scope::Body
      Runner.body_scope_verb(Gori::Verb::Chord.new("c"), body, keymap, reg).should be_nil # Global capture: already fired above
      Runner.body_scope_verb(Gori::Verb::Chord.new("/"), Gori::Verb::Scope::Sidebar, keymap, reg).should be_nil
      Runner.body_scope_verb(Gori::Verb::Chord.new("/"), body, keymap, reg).should_not be_nil
    end
  end

  describe "F8 — Compare goes to the Comparer, like every sibling Send verb" do
    comparer_src = File.read(File.join(__DIR__, "..", "..", "src", "gori", "tui", "runner", "comparer.cr"))

    it "navigates once BOTH slots are filled" do
      body = comparer_src[/private def comparer_add_pair.*?\n  end/m]
      body.should_not be_nil, "comparer_add_pair is gone — this scan rotted before the rule did"
      body.not_nil!.should contain("goto_tab(:comparer)")
    end

    it "stays put on a ONE-slot fill, where the next thing to do is mark the other flow" do
      {"comparer_add_selected", "comparer_add_repeater", "comparer_add_sitemap",
       "comparer_add_fuzz"}.each do |name|
        body = comparer_src[Regex.new("  def #{name}.*?\n  end", Regex::Options::MULTILINE)]
        body.should_not be_nil, "#{name} is gone"
        body.not_nil!.should_not contain("goto_tab"), "#{name} navigates off a half-filled diff"
      end
    end

    it "never points at the palette for a tab the Go-to picker reaches" do
      comparer_src.should_not contain("(^P)")
      comparer_src.should contain("open Comparer (0)")
    end
  end

  describe "F14/F15 — the export pair says what ↵ does" do
    it "reads `↵ export` on EXPORT ISSUES AS, which stores no preference" do
      ChoicePicker.for_export_format.footer_text.should contain("Enter:Export")
    end

    it "keeps `↵ set` on the three pickers that DO set something" do
      ChoicePicker.for_severity(2).footer_text.should contain("Enter:Set")
      ChoicePicker.for_status(0).footer_text.should contain("Enter:Set")
      ChoicePicker.for_probe_mode(1).footer_text.should contain("Enter:Set")
    end

    it "reads `↵ overwrite` once the destination card is warning about an existing file" do
      dir = File.tempname("gori-export-hint")
      Dir.mkdir_p(dir)
      begin
        path = File.join(dir, "issues.md")
        File.write(path, "old")
        ov = ExportOverlay.new(:issues_md, path)
        ov.footer_text.should contain("Enter:Write")
        # The first ↵ arms the overwrite and writes nothing — which is exactly the press that
        # reads as "nothing happened" while the strip still promises a write.
        ov.handle_key(TuiContract.key(Termisu::Input::Key::Enter)).should eq(:stay)
        ov.footer_text.should contain("Enter:Overwrite")
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end
end
