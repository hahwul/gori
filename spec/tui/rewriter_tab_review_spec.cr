require "../support/tui_probes"
require "../spec_helper"
require "../support/fake_host"
require "../support/memory_backend"
require "file_utils"

include Gori::Tui

# Seven things a review of the Rewriter tab found, each pinned at the controller so the
# surface that acts on the answer is the surface under test.
#
# Three are the highlight not following the rule the operator just acted on: `c` appended
# the copy to the end of its scope block and left the cursor on the original (so the `e` that
# almost always follows re-opened the wrong rule); an edit whose scope row moved the rule to
# the other block left `@sel` on the old index, i.e. on whatever slid into it; and a
# double-click on a rule row read as two selects where every sibling rule list opens the
# editor. Then the extract sub-tab's `a`/`d`, whose strip followed a rebind of `rewriter.add`
# / `rewriter.delete` while the handler kept matching the literal letters; the empty-state
# line, which named the literal too; the preview INPUT keeping the focus after the terminal
# shrank the pane it lives in out of the layout; and PgUp/PgDn/Home/End, which did nothing on
# any of the three lists.

private class EditorRecordingHost < FakeHost
  getter opened_rules = [] of Gori::Store::MatchRule?
  getter opened_extracts = [] of Gori::Store::ExtractRule?

  def open_rewriter_rule_editor(rule : Gori::Store::MatchRule?) : Nil
    @opened_rules << rule
  end

  def open_extract_rule_editor(rule : Gori::Store::ExtractRule?) : Nil
    @opened_extracts << rule
  end
end

private REWRITER_REVIEW_CA = File.tempname("gori-rewriter-review-ca")
Spec.after_suite { FileUtils.rm_rf(REWRITER_REVIEW_CA) }

private def with_rewriter_controller(&)
  root = File.tempname("gori-rewriter-review")
  Dir.mkdir_p(root)
  project = Gori::ProjectRegistry.new(root).temp("rewriterreview")
  session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
    Gori::Proxy::Tls::CertAuthority.load_or_create(REWRITER_REVIEW_CA), Gori::Verbs.registry, project)
  begin
    host = EditorRecordingHost.new(session, :rewriter)
    yield RewriterController.new(host), host, session
  ensure
    session.close
    FileUtils.rm_rf(root) if Dir.exists?(root)
  end
end

# The global library is process-wide state — see spec/tui/rewriter_move_refusal_spec.cr for
# why it is a file under its own GORI_HOME and not just the in-memory list.
private def with_globals(&)
  before = Gori::Settings.rewriter_rules
  counter = Gori::Settings.rewriter_next_rule_id
  prev_home = ENV["GORI_HOME"]?
  dir = File.tempname("gori-rewriter-review-globals")
  Dir.mkdir_p(dir)
  begin
    ENV["GORI_HOME"] = dir
    Gori::Settings.rewriter_rules = [] of Gori::Settings::RewriterRule
    Gori::Settings.rewriter_next_rule_id = 1_i64
    yield
  ensure
    prev_home ? (ENV["GORI_HOME"] = prev_home) : ENV.delete("GORI_HOME")
    Gori::Settings.rewriter_rules = before
    Gori::Settings.rewriter_next_rule_id = counter
    FileUtils.rm_rf(dir)
  end
end

private def with_rebind(overrides : Hash(String, Array(String)), &)
  prev = Gori::Settings.keymap_overrides
  begin
    Gori::Settings.keymap_overrides = overrides
    yield
  ensure
    Gori::Settings.keymap_overrides = prev
  end
end

private def add_project(rules : Gori::Rules, name : String, pattern : String = name) : Nil
  rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head, pattern, "x", name: name)
end

private def key(k : Termisu::Input::Key, mods : Termisu::Input::Modifier = :none,
                char : Char? = nil) : Termisu::Event::Key
  Termisu::Event::Key.new(k, mods, char)
end

private def down(ctl : RewriterController) : Nil
  ctl.handle_body_key(key(Termisu::Input::Key::Down))
end

private BODY = Rect.new(0, 0, 100, 40)

private def render(ctl : RewriterController, rect : Rect = BODY) : MemoryBackend
  backend = MemoryBackend.new(rect.w, rect.h)
  ctl.render_body(Screen.new(backend), rect, :body)
  backend
end

# The cell of the rules list's row `i`, in the same geometry the controller hit-tests with.
private def rule_row_cell(ctl : RewriterController, i : Int32) : {Int32, Int32}
  list_r, _, _ = ctl.@view.layout(BodyChrome.frame_inner(BODY, shell: ctl.body_shell?))
  {list_r.x + 3, list_r.y + 1 + i}
end

private def sub_row_cell(ctl : RewriterController, i : Int32) : {Int32, Int32}
  _, body = ctl.@view.sub_layout(BodyChrome.frame_inner(BODY, shell: ctl.body_shell?))
  {body.x + 3, body.y + 1 + i}
end

describe "Gori::Tui::RewriterController (tab review)" do
  it "shows unknown global rules as inert and refuses edit or duplicate" do
    with_globals do
      with_rewriter_controller do |ctl, host, session|
        Gori::Settings.rewriter_rules = [Gori::Settings::RewriterRule.new(
          1242_i64, true, "future", "request", "head", "POST /pay",
          "HTTP/1.1 200 OK", "future_short_circuit", "literal", "", "")]
        session.rules.reload(announce: false)

        screen = render(ctl)
        screen.contains?("?").should be_true
        screen.contains?("future_short_circuit").should be_true
        screen.contains?("unknown op").should be_true

        ctl.rewriter_edit
        host.opened_rules.should be_empty
        host.statuses.last.should contain("can't edit this rule")

        ctl.rewriter_duplicate
        session.rules.rules.size.should eq(1)
        host.statuses.last.should contain("can't duplicate this rule")

        edited = Gori::Tui::RewriterRuleOverlay.editing(ctl.selected_rule.not_nil!)
        ctl.apply_rewriter_rule(edited).should be_true
        host.statuses.last.should contain("can't edit this rule")
        session.rules.rules.first.op_label.should eq("future_short_circuit")

        ctl.rewriter_move(1)
        host.statuses.last.should contain("can't reorder this rule; use a newer gori")

        # Adding a known rule next to the inert global rule
        Gori::Settings.rewriter_rules = [
          Gori::Settings::RewriterRule.new(1242_i64, true, "future", "request", "head", "POST /pay", "HTTP/1.1 200 OK", "future_short_circuit", "literal", "", ""),
          Gori::Settings::RewriterRule.new(1243_i64, true, "known", "request", "head", "POST /pay", "HTTP/1.1 200 OK", "replace", "literal", "", ""),
        ]
        session.rules.reload(announce: false)
        down(ctl) # select 'known'
        ctl.selected_rule.not_nil!.name.should eq("known")
        ctl.rewriter_move(-1) # attempt to move up past inert 'future'
        host.statuses.last.should contain("can't reorder this rule; use a newer gori")
        session.rules.rules.map(&.name).should eq(["future", "known"])
      end
    end
  end

  describe "the highlight follows the rule the operator acted on" do
    it "lands on the copy after `c`, not on the original" do
      with_rewriter_controller do |ctl, _, session|
        add_project(session.rules, "one")
        add_project(session.rules, "two")
        add_project(session.rules, "three")
        ctl.selected_rule.try(&.name).should eq("one")
        ctl.rewriter_duplicate
        ctl.selected_rule.try(&.name).should eq("one copy")
        session.rules.rules.map(&.name).should eq(["one", "two", "three", "one copy"])
      end
    end

    it "stays on the original when the copy did not commit" do
      with_rewriter_controller do |ctl, host, session|
        add_project(session.rules, "one")
        add_project(session.rules, "two")
        session.store.close
        ctl.rewriter_duplicate
        host.statuses.last.should eq("rule NOT duplicated (project busy or settings not writable)")
        ctl.selected_rule.try(&.name).should eq("one")
      end
    end

    # The form's scope row is `s` one dialog in: the rule leaves its block for the END of the
    # other one, and the highlight has to go with it — `rewriter_scope_toggle` already did.
    it "follows a rule the editor re-homed to the global library" do
      with_globals do
        with_rewriter_controller do |ctl, _, session|
          add_project(session.rules, "p1")
          add_project(session.rules, "p2")
          down(ctl)
          p2 = ctl.selected_rule.should_not be_nil
          p2.name.should eq("p2")

          ov = RewriterRuleOverlay.editing(p2)
          ov.set_selected(RewriterRuleOverlay::ROW_SCOPE)
          ov.adjust(1) # this project → global
          ov.scope.global?.should be_true
          ctl.apply_rewriter_rule(ov).should be_true

          # Globals render first, so the moved rule is now row 0 and `p1` slid into row 1 —
          # the index the cursor used to be left on.
          session.rules.rules.map(&.name).should eq(["p2", "p1"])
          ctl.selected_rule.try(&.name).should eq("p2")
          ctl.selected_rule.try(&.global?).should be_true
        end
      end
    end
  end

  describe "a double-click on a row opens it" do
    it "edits the rule under the pointer" do
      with_rewriter_controller do |ctl, host, session|
        add_project(session.rules, "one")
        add_project(session.rules, "two")
        render(ctl)
        mx, my = rule_row_cell(ctl, 1)
        ctl.handle_click(BODY, mx, my) # the first press of the pair
        ctl.handle_double_click(BODY, mx, my).should be_true
        host.opened_rules.map { |r| r.try(&.name) }.should eq(["two"])
      end
    end

    it "does nothing in the card's empty space" do
      with_rewriter_controller do |ctl, host, session|
        add_project(session.rules, "one")
        render(ctl)
        mx, my = rule_row_cell(ctl, 5) # well below the one row
        ctl.handle_click(BODY, mx, my)
        ctl.handle_double_click(BODY, mx, my).should be_false
        host.opened_rules.should be_empty
      end
    end

    # Space answers "no commands for this area" on these two sub-tabs (no verb carries their
    # section), so a footer offering it was a key that does nothing.
    it "offers no space menu in the footer of the extract and bindings sub-tabs" do
      with_rewriter_controller do |ctl, _host, _session|
        2.times do
          ctl.pane_advance(1)
          ctl.footer_text.should_not contain("Space:Menu")
        end
      end
    end

    it "edits an extract rule on its sub-tab" do
      with_rewriter_controller do |ctl, host, session|
        session.bindings.add("TOK", "", Gori::ExtractKind::Cookie, "sid").should be_nil
        ctl.pane_advance(1)
        render(ctl)
        mx, my = sub_row_cell(ctl, 0)
        ctl.handle_click(BODY, mx, my)
        ctl.handle_double_click(BODY, mx, my).should be_true
        host.opened_extracts.map { |r| r.try(&.name) }.should eq(["TOK"])
      end
    end
  end

  # The `/` bar takes the card's top row and pushes the sub-tab strip down one; the strip's
  # hit-test read the unshifted rect, so a click on the bar switched sub-tabs and a click on
  # the drawn `Extract` label did not.
  it "hit-tests the sub-tab strip where it is drawn while the `/` bar is shown" do
    with_rewriter_controller do |ctl, _, session|
      add_project(session.rules, "one")
      ctl.rewriter_filter
      ctl.handle_list_filter_key(key(Termisu::Input::Key::LowerO, char: 'o'))
      ctl.handle_list_filter_key(key(Termisu::Input::Key::Enter))
      backend = render(ctl)
      y = (0...BODY.h).find { |row| backend.row(row).includes?("Extract") }.not_nil!
      x = backend.row(y).index("Extract").not_nil!
      ctl.handle_click(BODY, x, y - 1) # the bar's row, one above the strip
      ctl.@sub.should eq(:rules)
      ctl.handle_click(BODY, x, y)
      ctl.@sub.should eq(:extract)
    end
  end

  describe "the extract sub-tab's add/delete are the chords its strip names" do
    it "follows a rebind of rewriter.add" do
      with_rebind({"rewriter.add" => ["n"]}) do
        with_rewriter_controller do |ctl, host, _|
          ctl.pane_advance(1)
          ctl.footer_text.should contain("n:Add")
          ctl.handle_body_key(key(Termisu::Input::Key::LowerA, :none, 'a')).should be_false
          host.opened_extracts.should be_empty
          ctl.handle_body_key(key(Termisu::Input::Key::LowerN, :none, 'n')).should be_true
          host.opened_extracts.should eq([nil])
        end
      end
    end

    it "keeps the default `a` when nothing is rebound" do
      with_rebind({} of String => Array(String)) do
        with_rewriter_controller do |ctl, host, _|
          ctl.pane_advance(1)
          ctl.handle_body_key(key(Termisu::Input::Key::LowerA, :none, 'a')).should be_true
          host.opened_extracts.should eq([nil])
        end
      end
    end

    # The sub-tab's modifier guard (`^A` must not read as `a`) sits AFTER the chord arms, so
    # a rebind onto a Ctrl chord is not dead on this sub-tab alone.
    it "reaches a Ctrl chord through the sub-tab's modifier guard" do
      with_rebind({"rewriter.add" => ["ctrl-t"]}) do
        with_rewriter_controller do |ctl, host, _|
          ctl.pane_advance(1)
          ctl.footer_text.should contain("Ctrl+T:Add")
          ctl.handle_body_key(key(Termisu::Input::Key::LowerT, :ctrl, 't')).should be_true
          host.opened_extracts.should eq([nil])
          # …and an unrelated Ctrl letter still falls through to the keymap.
          ctl.handle_body_key(key(Termisu::Input::Key::LowerA, :ctrl, 'a')).should be_false
          host.opened_extracts.size.should eq(1)
        end
      end
    end

    it "follows a rebind of rewriter.delete" do
      with_rebind({"rewriter.delete" => ["shift-d"]}) do
        with_rewriter_controller do |ctl, host, session|
          session.bindings.add("TOK", "", Gori::ExtractKind::Cookie, "sid").should be_nil
          ctl.pane_advance(1)
          ctl.handle_body_key(key(Termisu::Input::Key::LowerD, :none, 'd')).should be_false
          session.bindings.rules.size.should eq(1)
          ctl.handle_body_key(key(Termisu::Input::Key::UpperD, :none, 'D')).should be_true
          host.statuses.last.should eq("extract rule deleted")
          session.bindings.rules.should be_empty
        end
      end
    end
  end

  describe "the empty-state line names the effective chord" do
    it "on the rules list" do
      with_rebind({"rewriter.add" => ["n"]}) do
        with_rewriter_controller do |ctl, _, _|
          render(ctl).contains?("no rules — n add · p preset").should be_true
        end
      end
    end

    # A filter that hides every rule is not a project with none: "add one" there would
    # answer a question nobody asked, and the way out is the filter.
    it "tells a filter with no match apart from an empty list" do
      with_rewriter_controller do |ctl, _, session|
        add_project(session.rules, "one")
        ctl.rewriter_filter
        ctl.handle_list_filter_key(key(Termisu::Input::Key::LowerZ, char: 'z'))
        ctl.handle_list_filter_key(key(Termisu::Input::Key::Enter))
        backend = render(ctl)
        backend.contains?("no rule matches — / edits the filter").should be_true
        backend.contains?("preset").should be_false
      end
    end

    it "on the extract sub-tab" do
      with_rebind({"rewriter.add" => ["n"]}) do
        with_rewriter_controller do |ctl, _, _|
          ctl.pane_advance(1)
          render(ctl).contains?("no extract rules — press n to add one").should be_true
        end
      end
    end
  end

  describe "the preview keeps the focus only while it is drawn" do
    it "falls back to the list when the terminal shrinks the pair away" do
      with_rewriter_controller do |ctl, _, _|
        render(ctl)
        down(ctl) # empty rule list → ↓ enters the preview input
        ctl.@focus.should eq(:preview_in)
        ctl.body_badge.should eq(:editor)
        render(ctl, Rect.new(0, 0, 100, 8)) # below LIST_MIN_H + PREVIEW_MIN_H
        ctl.@focus.should eq(:list)
        ctl.body_badge.should eq(:body)
      end
    end
  end

  # `Rules.host_matches?` is written against the BARE host — that is what `ClientConn` and the
  # h2 relay hand the rewrite seam, both of them splitting the port off first. The preview pane
  # read the `Host:` header raw, so a sample pasted out of a captured flow (`Host: acme.test:8443`
  # is what a non-443 target looks like) matched no glob at all: a host-scoped rule previewed as
  # a rule that changed nothing, which is indistinguishable from a pattern that missed — on the
  # one screen that exists to try a rule before it rewrites live traffic.
  describe "the preview host is the bare host, as the wire sees it" do
    it "drops the port so a host-scoped rule previews the way it fires" do
      with_rewriter_controller do |ctl, _host, session|
        session.rules.add(Gori::Store::RuleTarget::Request, Gori::Store::RulePart::Head,
          "X-Trace", "on", op: Gori::Store::RuleOp::AddHeader, host: "acme.test").should be_true
        ctl.@preview_input.set_text("GET / HTTP/1.1\nHost: acme.test:8443\n\nhi\n")
        render(ctl)

        ctl.preview_host.should eq("acme.test")
        ctl.@out.copy_all.should contain("X-Trace: on")
      end
    end

    it "leaves an IPv6 literal whole" do
      with_rewriter_controller do |ctl, _host, _session|
        ctl.@preview_input.set_text("GET / HTTP/1.1\nHost: [::1]:8443\n\n")
        render(ctl)
        ctl.preview_host.should eq("::1")
      end
    end
  end

  describe "page keys move the focused list" do
    it "steps and clamps the rules list" do
      with_rewriter_controller do |ctl, _, session|
        4.times { |i| add_project(session.rules, "r#{i}") }
        ctl.body_scroll(2).should be_true
        ctl.selected_rule.try(&.name).should eq("r2")
        ctl.body_scroll(100).should be_true # End: past the end clamps
        ctl.selected_rule.try(&.name).should eq("r3")
        ctl.body_scroll(-100).should be_true
        ctl.selected_rule.try(&.name).should eq("r0")
      end
    end

    it "steps the extract list, and leaves the preview panes to their own keys" do
      with_rewriter_controller do |ctl, _, session|
        session.bindings.add("A", "", Gori::ExtractKind::Cookie, "a").should be_nil
        session.bindings.add("B", "", Gori::ExtractKind::Cookie, "b").should be_nil
        ctl.pane_advance(1)
        ctl.body_scroll(5).should be_true
        ctl.selected_extract_rule.try(&.name).should eq("B")
        ctl.pane_advance(-1)
        render(ctl)
        down(ctl)
        ctl.@focus.should eq(:preview_in)
        ctl.body_scroll(5).should be_false
      end
    end
  end
end

# The resting filter label rides the MATCH & REPLACE card's border, so it is drawn only when
# that card is: a one-row body has no card, and the label used to stand there alone.
describe "RewriterController filter label" do
  it "rides the rules card's border, and is absent when no card is drawn" do
    with_rewriter_controller do |ctl, _host, session|
      add_project(session.rules, "one")
      render(ctl).row(1).should contain("╭─ MATCH & REPLACE ─ / filter ─")
      render(ctl, Rect.new(0, 0, 100, 1)).row(0).should_not contain("/ filter")
    end
  end
end

describe "Rewriter list redraws" do
  it "keeps the selected scope when two rows share a numeric id" do
    with_globals do
      with_rewriter_controller do |ctl, _, session|
        add_project(session.rules, "local")
        id = session.rules.rules.first.id
        Gori::Settings.rewriter_rules = [Gori::Settings::RewriterRule.new(
          id, false, "global", "request", "head", "a", "b", "replace", "literal", "", "")]
        session.rules.reload(announce: false)
        down(ctl)
        ctl.selected_rule.not_nil!.name.should eq("local")
        ctl.rewriter_filter
        ctl.handle_list_filter_key(key(Termisu::Input::Key::LowerL, char: 'l'))
        ctl.selected_rule.not_nil!.name.should eq("local")
        ctl.handle_list_filter_key(key(Termisu::Input::Key::Escape))
        ctl.selected_rule.not_nil!.name.should eq("local")
      end
    end
  end

  it "lets the user clear a held filter after the last row disappears" do
    with_rewriter_controller do |ctl, _, session|
      add_project(session.rules, "one")
      ctl.rewriter_filter
      ctl.handle_list_filter_key(key(Termisu::Input::Key::LowerO, char: 'o'))
      ctl.handle_list_filter_key(key(Termisu::Input::Key::Enter))
      session.store.delete_rule(session.rules.rules.first.id)
      ctl.on_external_change
      ctl.rewriter_filter
      ctl.list_filter_editing?.should be_true
      ctl.handle_list_filter_key(key(Termisu::Input::Key::Escape))
      ctl.@filter.active?.should be_false
    end
  end

  it "uses the visible page size while typing into the filter" do
    with_rewriter_controller do |ctl, _, session|
      add_project(session.rules, "one")
      ctl.rewriter_filter
      rect = Rect.new(0, 0, 90, 21)
      render(ctl, rect)
      ctl.page_rows.should eq(ctl.@view.list_row_capacity(Rect.new(0, 1, 90, 20)) - 2)
    end
  end

  it "only refreshes the output when visible and catches up on resize" do
    with_rewriter_controller do |ctl, _, _|
      render(ctl)
      before = ctl.@out.copy_all
      ctl.@preview_input.set_text("second sample")
      render(ctl, Rect.new(0, 0, 100, 8))
      ctl.@out.copy_all.should eq(before)
      render(ctl)
      ctl.@out.copy_all.should eq("second sample")
    end
  end
end

describe "Rewriter mouse coordinates during filter editing" do
  it "tracks the drawn preview row while dragging across the first line" do
    with_rewriter_controller do |ctl, _, session|
      add_project(session.rules, "one")
      ctl.@preview_input.set_text("first\nsecond\nthird")
      ctl.rewriter_filter
      rect = Rect.new(0, 0, 90, 20)
      render(ctl, rect)
      body = ctl.@view.preview_input_body(Rect.new(0, 1, 90, 19))
      ctl.handle_click(rect, body.x, body.y)
      ctl.handle_drag(rect, body.x + 4, body.y)
      ctl.@preview_input.selection_text.should eq("firs")
    end
  end

  it "does not open a rule from a double click on the list border" do
    with_rewriter_controller do |ctl, host, session|
      add_project(session.rules, "one")
      render(ctl)
      list = ctl.@view.layout(BODY).first
      ctl.handle_click(BODY, list.x, list.y + 1)
      ctl.handle_double_click(BODY, list.x, list.y + 1).should be_false
      host.opened_rules.should be_empty
    end
  end
end

# Exercise the selection model with display rows alone. Two rows share
# their rule id and differ only in which table the view is showing.
private class DisplayRowsController < RewriterController
  property rows = [] of Gori::Bindings::Row

  private def binding_rows : Array(Gori::Bindings::Row)
    @rows
  end
end

describe "Rewriter binding selection" do
  it "keeps the same slot after rows above it disappear" do
    with_rewriter_controller do |_, host, _|
      ctl = DisplayRowsController.new(host)
      ctl.rows = ["first", "second", "third"].map do |slot|
        Gori::Bindings::Row.new("LABEL", 1_i64, "", "info", true, nil, nil, slot)
      end
      2.times { ctl.pane_advance(1) }
      ctl.handle_wheel(2)
      render(ctl)
      ctl.before_external_change
      ctl.rows.shift
      ctl.on_external_change
      ctl.@sub_sel.should eq(1)
      render(ctl)
      ctl.rows.unshift(Gori::Bindings::Row.new("OTHER", 2_i64, "", "info", true, nil, nil))
      ctl.on_enter
      ctl.@sub_sel.should eq(2)
    end
  end
end
