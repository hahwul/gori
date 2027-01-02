require "../../support/tui_contract"
require "../../support/tui_probes"

include Gori::Tui

private def with_fuzzer_controller(&)
  TuiContract.with_session("fuzz") do |session|
    yield FuzzerController.new(FakeHost.new(session)), session
  end
end

private def fuzz_result(idx : Int32, shape : Int64 = idx.to_i64) : Gori::Fuzz::Result
  Gori::Fuzz::Result.new(idx.to_i64, ["p#{idx}"], nil, 200, 10_i64 + idx, 3, 1, 1000_i64,
    nil, false, false, nil, shape: shape)
end

# A finished run of `rows` on RESULTS.
private def finished_results(ctl : FuzzerController, rows : Array(Gori::Fuzz::Result)) : FuzzerView
  ctl.fuzz_new
  view = ctl.current_view.not_nil!
  view.load_request("https://h", "GET /?x=1 HTTP/1.1\r\nHost: h\r\n\r\n", false, "")
  view.begin_run(rows.size.to_i64)
  rows.each { |r| view.append_result(r) }
  view.finish_run("done")
  view.focus_pane(:results)
  view
end

private def page_key(k : Termisu::Input::Key) : Termisu::Event::Key
  Termisu::Event::Key.new(k)
end

private PAGE_KEYS = {Termisu::Input::Key::Home, Termisu::Input::Key::End,
                     Termisu::Input::Key::PageUp, Termisu::Input::Key::PageDown}

describe FuzzerController do
  describe "PgUp/PgDn/Home/End over RESULTS (#1443)" do
    it "declines them to the Runner's page route and moves the selection there" do
      with_fuzzer_controller do |ctl|
        view = finished_results(ctl, (0...50).map { |i| fuzz_result(i) })
        view.select_result_row(25)

        PAGE_KEYS.each { |k| ctl.handle_body_key(page_key(k)).should be_false }
        view.results_selected_index.should eq(25) # declined, not acted on

        # The Runner sends Home/End as ±JUMP_ROWS; `results_move` clamps them.
        ctl.body_scroll(-Runner::JUMP_ROWS).should be_true
        view.results_selected_index.should eq(0)
        ctl.body_scroll(Runner::JUMP_ROWS).should be_true
        view.results_selected_index.should eq(49)
      end
    end

    it "pages by the rows RESULTS drew last frame" do
      with_fuzzer_controller do |ctl|
        view = finished_results(ctl, (0...50).map { |i| fuzz_result(i) })
        ctl.page_rows.should eq(1) # nothing drawn yet

        view.render(Screen.new(MemoryBackend.new(120, 40)), Rect.new(0, 0, 120, 40))
        step = ctl.page_rows.not_nil!
        step.should be > 1
        ctl.body_scroll(step).should be_true
        view.results_selected_index.should eq(step)
        ctl.body_scroll(-step).should be_true
        view.results_selected_index.should eq(0)
      end
    end

    # Grouped by shape (#1351) the list is the clusters' lines, so End lands on the last line
    # drawn, never on a member of a folded cluster.
    it "jumps over the grouped lines as drawn" do
      with_fuzzer_controller do |ctl|
        # A ×3 (0,1,2) · B ×2 (3,4) · C ×1 (5): rare first puts C, then B, then A last.
        shapes = [0xa_i64, 0xa_i64, 0xa_i64, 0xb_i64, 0xb_i64, 0xc_i64]
        view = finished_results(ctl, shapes.map_with_index { |s, i| fuzz_result(i, s) })
        ctl.fuzz_toggle_group

        ctl.body_scroll(Runner::JUMP_ROWS).should be_true
        view.results_selected_index.should eq(2)
        view.selected_result.not_nil!.index.should eq(0) # A's header, its members folded

        view.fold_group(true).should be_true # open A: its members follow its header
        ctl.body_scroll(Runner::JUMP_ROWS).should be_true
        view.results_selected_index.should eq(4)
        view.selected_result.not_nil!.index.should eq(2)
        ctl.body_scroll(-Runner::JUMP_ROWS).should be_true
        view.results_selected_index.should eq(0)
      end
    end

    it "leaves the keys to DETAIL, whose read pane owns them" do
      with_fuzzer_controller do |ctl|
        view = finished_results(ctl, (0...50).map { |i| fuzz_result(i) })
        view.open_detail
        view.focus.should eq(:detail)
        ctl.handle_body_key(page_key(Termisu::Input::Key::Home)).should be_true
        ctl.body_scroll(Runner::JUMP_ROWS).should be_false
        ctl.page_rows.should be_nil
      end
    end
  end
end

# ^Q's second press saves and says "chain saved" — but only over a committed save: a refused
# one has already said "NOT saved", and painting success over it hid the lost write.
describe "FuzzerController#fuzz_focus_chain_pane" do
  it "does not claim the chain saved when the store refused the write" do
    with_fuzzer_controller do |ctl|
      host = ctl.@host.as(FakeHost)
      ctl.fuzz_new
      view = ctl.current_view.not_nil!
      view.load_request("https://h", "§x§ HTTP/1.1\r\nHost: h\r\n\r\n", false, "")
      view.focus_pane(:template)
      ctl.fuzz_focus_chain_pane # in a marker → opens the pane
      view.chain_pane_active?.should be_true
      "rot13".each_char { |c| view.handle_chain_pane_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerA, char: c)) }
      host.session.store.@db.exec("CREATE TRIGGER block_fuzz_update BEFORE UPDATE ON fuzz_sessions " \
                                  "BEGIN SELECT RAISE(ABORT, 'blocked'); END")

      ctl.fuzz_focus_chain_pane

      host.statuses.last.should contain("NOT saved")
    end
  end
end

# Esc on the converter list Tab opened closes the list; only the next esc discards the chain.
describe "FuzzerController esc in the CHAIN pane" do
  it "closes an open converter list before it discards the chain" do
    with_fuzzer_controller do |ctl|
      ctl.fuzz_new
      view = ctl.current_view.not_nil!
      view.load_request("https://h", "§x§ HTTP/1.1\r\nHost: h\r\n\r\n", false, "")
      view.focus_pane(:template)
      ctl.fuzz_focus_chain_pane
      "md5".each_char { |c| view.handle_chain_pane_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerA, char: c)) }
      tab = Termisu::Event::Key.new(Termisu::Input::Key::Tab)
      2.times { ctl.handle_editor_tab(tab) } # accept md5, then list every converter
      esc = Termisu::Event::Key.new(Termisu::Input::Key::Escape)
      ctl.handle_body_key(esc)
      view.chain_pane_active?.should be_true
      view.@chain_pane.value.should eq("md5 > ")
      ctl.handle_body_key(esc)
      view.chain_pane_active?.should be_false
    end
  end
end

# The Set and Advanced cards commit to the view they were opened on. Reconcile runs under the
# modal, so a peer closing that session re-anchors `current_view` on a neighbour.
describe "FuzzerController — a card's commit after a peer closed its session" do
  it "does not write a Set edit into the neighbour" do
    with_fuzzer_controller do |ctl, session|
      ctl.fuzz_from_request("https://a.invalid", "GET /a?x=§1§ HTTP/1.1\r\nHost: a\r\n\r\n", false, nil)
      ctl.fuzz_from_request("https://b.invalid", "GET /b?y=§1§ HTTP/1.1\r\nHost: b\r\n\r\n", false, nil)
      ctl.view_at(1).not_nil!.apply_set(nil, SetSpec.new(:list, "b-own\n"))
      ctl.jump_subtab(0)
      ctl.save_all
      a = ctl.view_at(0).not_nil!
      b = ctl.view_at(1).not_nil!
      before = b.set_specs.map(&.value)
      session.store.delete_fuzz_session(ctl.db_id_at(0).not_nil!).should be_true
      ctl.reconcile
      ctl.apply_fuzz_set(a, 0, SetSpec.new(:list, "other\n"))
      b.set_specs.map(&.value).should eq(before)
    end
  end

  it "does not reach a running neighbour's live Config with an Advanced edit" do
    with_fuzzer_controller do |ctl, session|
      ctl.fuzz_from_request("https://a.invalid", "GET /a?x=§1§ HTTP/1.1\r\nHost: a\r\n\r\n", false, nil)
      ctl.fuzz_from_request("https://b.invalid", "GET /b?y=§1§ HTTP/1.1\r\nHost: b\r\n\r\n", false, nil)
      ctl.save_all
      b = ctl.view_at(1).not_nil!
      b.begin_run(nil) # mid-sweep: its Config is shared with the live engine
      ctl.jump_subtab(0)
      a = ctl.view_at(0).not_nil!
      flipped = a.advanced_snapshot.copy_with(follow: !b.config.follow_redirects?)
      session.store.delete_fuzz_session(ctl.db_id_at(0).not_nil!).should be_true
      ctl.reconcile
      before = b.config.follow_redirects?
      ctl.apply_fuzz_advanced(a, flipped)
      b.config.follow_redirects?.should eq(before)
    end
  end

  # ← on CONFIG focuses TEMPLATE and ↵ cycles the mode (`edit_config`, `activate_config_row`).
  it "names the Mode row's real keys" do
    with_fuzzer_controller do |ctl, _session|
      ctl.fuzz_new
      v = ctl.current_view.not_nil!
      v.focus_pane(:config)
      4.times { v.form_move(1) unless v.config_row == :mode }
      v.config_row.should eq(:mode)
      hint = ctl.footer_text(menu: ctl.footer_menu)
      hint.should contain("→/Enter:Next mode  Ctrl+R:Run  Left:Template")
      hint.should_not contain("Open editor")
    end
  end
end

# At 80x24 the CONFIG footer read `→/↵ next mode · ← template · ↑/↓ row · ^R run · ↹ pane …`:
# with no `cmds` segment for `Chrome.fit_hints` to anchor on, `esc sub-tabs` was cut first.
describe "FuzzerController — CONFIG footer on an 80-column row" do
  it "keeps the menu and the way out on every row" do
    with_fuzzer_controller do |ctl, _session|
      ctl.fuzz_new
      v = ctl.current_view.not_nil!
      v.apply_set(nil, SetSpec.new(:list, "aa")) # so the :set row exists
      v.focus_pane(:config)
      rows = [] of Symbol
      6.times do
        rows << v.config_row
        small = Chrome.status_row(ctl.shortcut_hints(ctl.footer_menu).navigation!, "BODY", 40)
        small.should contain("Space:Menu")
        small.should contain("Esc:Strip")
        unless ConsoleGlyphs.ascii?
          action = {:set => "Edit set", :add => "Add", :mode => "Next mode", :together => "Next size"}[v.config_row]? || "Advanced"
          small.should contain(":#{action}"), small
        end
        hint = ctl.footer_text(menu: ctl.footer_menu)
        ctl.footer_text(57, ctl.footer_menu).should end_with("Space:Menu  Esc:Strip"), hint
        v.form_move(1)
      end
      rows.uniq.should eq([:set, :add, :mode, :together, :advanced])
    end
  end
end

# `space → o sort · m matched · v dist` read as if `m` and `v` were behind `space` too.
describe "FuzzerController — RESULTS footer" do
  it "names the direct keys before the menu paths, and keeps the tail at 80 columns" do
    with_fuzzer_controller do |ctl, _session|
      finished_results(ctl, [fuzz_result(0), fuzz_result(1)])
      hint = ctl.footer_text(menu: ctl.footer_menu)
      first_path = hint.index!("Space →")
      hint.index!(":Matched").should be < first_path
      hint.index!(":Dist").should be < first_path
      hint.index!(":Run").should be < first_path
      ctl.footer_text(57, ctl.footer_menu).should end_with("Space:Menu  Esc:Strip")
    end
  end
end

describe "FuzzerController — an edit made while a run is going" do
  it "toasts once per run that it applies to the next run" do
    with_fuzzer_controller do |ctl|
      host = ctl.@host.as(FakeHost)
      ctl.fuzz_new
      view = ctl.current_view.not_nil!
      view.begin_run(nil)
      ctl.drain_events
      host.statuses.none?(&.includes?("next run")).should be_true
      view.cycle_mode_forward
      ctl.drain_events.should be_true
      view.target_insert('x')
      ctl.drain_events
      host.statuses.count(&.includes?("next run")).should eq(1)
      view.finish_run("done")
      view.begin_run(nil)
      view.cycle_mode_forward
      ctl.drain_events
      host.statuses.count(&.includes?("next run")).should eq(2)
    end
  end
end

# `9 hits / 9 sent` under a success toast, on a run with no match rule: every response passes
# then, so the line reported nine findings for a sweep that judged nothing.
describe "FuzzerController.done_line" do
  run = ->(rule : String?) do
    view = FuzzerView.new
    view.load_request("https://h", "GET /?x=1 HTTP/1.1\r\nHost: h\r\n\r\n", false, "")
    view.matcher.match_status = rule
    view.begin_run(2_i64)
    2.times do |i|
      view.append_result(Gori::Fuzz::Result.new(i.to_i64, ["p#{i}"], nil, 200, 1_i64, 1, 1, 1_i64, nil, true, false, nil))
    end
    view.finish_run("done")
    view
  end

  it "names the missing rule, at info level" do
    FuzzerController.done_line(run.call(nil), " on GET /", "")
      .should eq({:info, "Fuzzer: 2 sent on GET / — no match rule"})
  end

  it "counts hits under a rule, as a success when there are any" do
    FuzzerController.done_line(run.call("200"), " on GET / (stopped)", " · macro: 1 failed")
      .should eq({:success, "Fuzzer: 2 hits / 2 sent on GET / (stopped) · macro: 1 failed"})
  end

  # A sweep against a dead port finished as "✓ 200 sent"; the CLI says `200 errors` (W#4).
  failing = ->(errors : Int32, total : Int32) do
    view = FuzzerView.new
    view.load_request("https://h", "GET /?x=1 HTTP/1.1\r\nHost: h\r\n\r\n", false, "")
    view.begin_run(total.to_i64)
    total.times do |i|
      err = i < errors ? "connect failed: 127.0.0.1:9 — host unreachable" : nil
      view.append_result(Gori::Fuzz::Result.new(i.to_i64, ["p#{i}"], nil, err ? nil : 200, 1_i64, 1, 1, 1_i64, err, false, false, nil))
    end
    view.finish_run("done")
    view
  end

  it "reports a run where every request failed as an error" do
    FuzzerController.done_line(failing.call(3, 3), " on GET /", "")
      .should eq({:error, "Fuzzer: all 3 failed on GET /"})
  end

  it "counts errors beside the sent count, and warns when most failed" do
    FuzzerController.done_line(failing.call(1, 4), " on GET /", "")
      .should eq({:info, "Fuzzer: 4 sent, 1 error on GET / — no match rule"})
    FuzzerController.done_line(failing.call(3, 4), " on GET /", "")[0].should eq(:warn)
  end
end

describe "FuzzerController — prepared peer tab" do
  it "picks up a tab authored through MCP and builds the same run as a hand-made tab" do
    with_fuzzer_controller do |ctl, session|
      args = JSON.parse({"template" => "GET /?q=§x§ HTTP/1.1\r\nHost: h\r\n\r\n",
                         "url" => "http://h", "payloads" => [{"list" => ["a", "b"]}], "name" => "peer draft"}.to_json)
      tools = Gori::MCP::Tools.new(session.store, allow_actions: true, verify_upstream: false,
        denied_permissions: Set{"send"})
      result = tools.call("create_fuzzer", args)
      result.is_error.should be_false, result.text
      ctl.reconcile
      ctl.count.should eq(1)
      view = ctl.view_at(0).not_nil!
      view.name.should eq("peer draft")
      host = ctl.@host.as(FakeHost)
      host.notifications.latest.not_nil!.message.should eq("Fuzzer tab added: peer draft")
      host.notifications.latest.not_nil!.goto.not_nil!.session_id.should eq(ctl.db_id_at(0))
      prepared, error = view.build_engine(false, session.scope, project: session.store)
      error.should be_nil
      manual = FuzzerView.new
      manual.load_request("http://h", args["template"].as_s, false, "")
      manual.apply_set(nil, SetSpec.list(["a", "b"]))
      handmade, error = manual.build_engine(false, session.scope, project: session.store)
      error.should be_nil
      prepared.not_nil!.total.should eq(handmade.not_nil!.total)
      ctl.stop_all
    end
  end
end

# Records the kind a toast was raised with — FakeHost keeps only the text.
private class KindedFuzzHost < FakeHost
  getter kinded = [] of {String, Symbol}

  def status(message : String, kind : Symbol) : Nil
    @kinded << {message, kind}
    super
  end
end

describe "FuzzerController#fuzz_run refusals" do
  # A plan refusal is a sentence the 59-column toast cuts, and it was a plain toast, so the
  # Notifications card (which keeps `:error` toasts only) never had it either.
  it "raises a plan refusal as an :error toast" do
    with_fuzzer_controller do |_, session|
      host = KindedFuzzHost.new(session)
      ctl = FuzzerController.new(host)
      ctl.fuzz_new
      view = ctl.current_view.not_nil!
      view.load_request("https://h", "GET /?x=1 HTTP/1.1\r\nHost: h\r\n\r\n", false, "") # no marker
      view.apply_set(nil, Gori::Tui::SetSpec.list(["a"]))
      ctl.fuzz_run
      host.kinded.size.should eq(1)
      host.kinded.first[1].should eq(:error)
    end
  end
end

# Records every confirm and holds its action unanswered: the operator pressed esc / cancel
# unless the example runs `pending` itself.
private class DecliningFuzzHost < FakeHost
  getter asked = [] of {String, String, Bool}
  property pending : Proc(Nil)?

  def confirm(title : String, message : String, *, confirm_label : String, danger : Bool,
              return_to : Symbol = :none, &action : -> Nil) : Nil
    @asked << {title, message, danger}
    @pending = action
  end
end

# A finished, never-saved run of `rows` results on a session that can run again. `hits` rows
# match under a real match rule (status 200); with `hits: nil` the run has no rule at all.
private def unsaved_fuzz_run(ctl : FuzzerController, payloads : Array(String), rows : Int32 = 2,
                             hits : Int32? = 1) : FuzzerView
  ctl.fuzz_from_request("http://a.invalid", "GET /?x=§1§ HTTP/1.1\r\nHost: a.invalid\r\n\r\n", false, nil)
  view = ctl.current_view.not_nil!
  view.apply_set(nil, SetSpec.list(payloads))
  view.matcher.match_status = "200" if hits
  view.begin_run(rows.to_i64)
  rows.times do |i|
    hit = !hits.nil? && i < hits
    view.append_result(Gori::Fuzz::Result.new(i.to_i64, ["p#{i}"], nil, hit ? 200 : 404, 10_i64, 3, 1,
      1000_i64, nil, hit, false, nil, shape: i.to_i64))
  end
  view.finish_run("done")
  view
end

# ^R replaced RESULTS and deleted the run's private spool without a word, while loading a saved
# run over the same rows asked first. It asks now, but only over a run that found something,
# and ↵ runs: tweak-and-re-run is the loop, and `^R ↵` must always run.
describe "FuzzerController#fuzz_run over unsaved results" do
  it "names only the live save command after canceling the replacement" do
    old = Gori::Settings.keymap_overrides
    with_fuzzer_controller do |_, session|
      host = DecliningFuzzHost.new(session)
      ctl = FuzzerController.new(host)
      unsaved_fuzz_run(ctl, ["a", "b"])
      {["ctrl-y"], [] of String}.each do |keys|
        Gori::Settings.keymap_overrides = {"fuzz.save-results" => keys}
        ctl.fuzz_run
        message = host.asked.last[1]
        message.should contain(keys.empty? ? "Ctrl+P → Save results" : "Ctrl+Y")
        message.should_not contain("⇧E")
      end
    end
  ensure
    Gori::Settings.keymap_overrides = old if old
  end

  it "pauses on a run with hits, and keeps them when the operator cancels" do
    with_fuzzer_controller do |_, session|
      host = DecliningFuzzHost.new(session)
      ctl = FuzzerController.new(host)
      view = unsaved_fuzz_run(ctl, ["a", "b"])
      view.results_saveable?.should be_true
      ctl.fuzz_run
      host.asked.size.should eq(1)
      title, message, danger = host.asked.first
      title.should eq("REPLACE UNSAVED RESULTS")
      message.should contain("2-row run (1 hit) has not been saved")
      danger.should be_false # ↵ runs
      view.running?.should be_false
      view.result_count.should eq(2)
      view.results_saveable?.should be_true # ⇧E can still keep them

      host.pending.not_nil!.call # …and `run` on the card starts it
      view.running?.should be_true
      ctl.stop_all
    end
  end

  it "re-runs a sweep that found nothing with no card" do
    with_fuzzer_controller do |_, session|
      [0, nil].each do |hits|
        host = DecliningFuzzHost.new(session)
        ctl = FuzzerController.new(host)
        view = unsaved_fuzz_run(ctl, ["a", "b"], hits: hits) # no hit / no match rule at all
        view.results_saveable?.should be_true
        ctl.fuzz_run
        host.asked.should be_empty
        view.running?.should be_true
        ctl.stop_all
      end
    end
  end

  # The unused-set sentence was on the run-start line only: after the first requests had gone,
  # on a toast the next keypress replaced.
  it "asks before a run whose mode leaves a payload set unused, and ↵ runs it" do
    with_fuzzer_controller do |_, session|
      host = DecliningFuzzHost.new(session)
      ctl = FuzzerController.new(host)
      ctl.fuzz_from_request("http://a.invalid", "GET /?x=§1§&y=§2§ HTTP/1.1\r\nHost: a.invalid\r\n\r\n", false, nil)
      view = ctl.current_view.not_nil!
      view.apply_set(nil, SetSpec.list(["a"]))
      view.apply_set(nil, SetSpec.list(["b"])) # sniper draws from the first set only
      ctl.fuzz_run
      host.asked.size.should eq(1)
      title, message, danger = host.asked.first
      title.should eq("RUN FUZZ")
      message.should contain("1 payload set will not be used")
      danger.should be_false
      view.running?.should be_false
      host.pending.not_nil!.call
      view.running?.should be_true
      ctl.stop_all
    end
  end

  it "folds the question into the large-run card, which ↵ still runs" do
    with_fuzzer_controller do |_, session|
      host = DecliningFuzzHost.new(session)
      ctl = FuzzerController.new(host)
      view = unsaved_fuzz_run(ctl, (1..1001).map(&.to_s))
      ctl.fuzz_run
      host.asked.size.should eq(1)
      title, message, danger = host.asked.first
      title.should eq("RUN FUZZ")
      message.should contain("has not been saved and will be replaced")
      danger.should be_false
      view.running?.should be_false

      quiet = DecliningFuzzHost.new(session)
      ctl2 = FuzzerController.new(quiet)
      unsaved_fuzz_run(ctl2, (1..1001).map(&.to_s), hits: 0)
      ctl2.fuzz_run
      quiet.asked.first[1].should_not contain("has not been saved")
    end
  end

  it "re-runs without asking once the results are saved" do
    with_fuzzer_controller do |_, session|
      host = DecliningFuzzHost.new(session)
      ctl = FuzzerController.new(host)
      view = unsaved_fuzz_run(ctl, ["a", "b"])
      view.finish_results_save(7_i64)
      view.results_saveable?.should be_false
      ctl.fuzz_run
      host.asked.should be_empty
      view.running?.should be_true
      ctl.stop_all
    end
  end

  it "says the same sentence on the history-load card" do
    with_fuzzer_controller do |_, session|
      host = DecliningFuzzHost.new(session)
      ctl = FuzzerController.new(host)
      unsaved_fuzz_run(ctl, ["a", "b"])
      ctl.save_all
      ctl.load_saved_run(1_i64)
      host.asked.first[0].should eq("REPLACE UNSAVED RESULTS")
      host.asked.first[1].should contain("2-row run (1 hit) has not been saved and will be replaced")
    end
  end
end

# The READ half of the TEMPLATE's ⌃Home/⌃End: INS honoured the modifier (`buffer_jump?`), the
# READ arm did not and stopped at the line's edge. See the Repeater REQUEST's twin.
describe "FuzzerController ⌃Home/⌃End on the READ template" do
  it "jumps the buffer and extends the READ selection to its end, ⌥ alike" do
    {Termisu::Input::Modifier::Ctrl, Termisu::Input::Modifier::Alt}.each do |mod|
      with_fuzzer_controller do |ctl|
        ctl.fuzz_new
        v = ctl.current_view.not_nil!
        v.load_request("https://h", "GET /?x=1 HTTP/1.1\r\nHost: h\r\n\r\n", false, "")
        v.focus_pane(:template)
        v.template_insert?.should be_false
        ctl.handle_body_key(page_key(Termisu::Input::Key::Down)).should be_true
        2.times { ctl.handle_body_key(page_key(Termisu::Input::Key::Right)) }
        ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::End, mod | Termisu::Input::Modifier::Shift)).should be_true
        v.template_copy_text.should start_with("st: h\n")

        ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Home, mod)).should be_true
        ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::End, Termisu::Input::Modifier::Shift))
        v.template_copy_text.should eq("GET /?x=1 HTTP/1.1")
      end
    end
  end
end

describe "FuzzerController — session hints" do
  it "uses the current bindings on Fuzzer arrival without reviving cleared defaults" do
    previous = Gori::Settings.keymap_overrides
    with_fuzzer_controller do |_, session|
      host = FakeHost.new(session)
      ctl = FuzzerController.new(host)
      Gori::Settings.keymap_overrides = {"fuzz.automark" => [] of String, "fuzz.run" => [] of String}
      ctl.fuzz_new
      host.statuses.last.should eq("i/Enter edit the target URL")
      host.statuses.last.should_not match(/(Ctrl\+|\^)[AR]/)
      ctl.fuzz_from_request("https://example.com", "GET / HTTP/1.1\r\n\r\n", false, nil)
      host.statuses.last.should contain("Focus Template")
      host.statuses.last.should_not match(/(Ctrl\+|\^)[AR]/)
      Gori::Settings.keymap_overrides = {"fuzz.automark" => ["ctrl-y"]}
      ctl.fuzz_from_request("https://example.com", "GET / HTTP/1.1\r\n\r\n", false, nil)
      host.statuses.last.should contain("Ctrl+Y auto-mark")
    end
  ensure
    Gori::Settings.keymap_overrides = previous if previous
  end
end

# The CONFIG column is where a run is set up, and `^R run` sat fourth on every row: an
# 80-column row kept the row's own key and `↑/↓ row` and never named the key that starts it.
describe "FuzzerController — the run key on an 80-column row" do
  it "names ^R run on every CONFIG row" do
    with_fuzzer_controller do |ctl, _session|
      ctl.fuzz_new
      v = ctl.current_view.not_nil!
      v.apply_set(nil, SetSpec.new(:list, "aa"))
      v.focus_pane(:config)
      seen = [] of Symbol
      6.times do
        seen << v.config_row
        row = Chrome.status_row(ctl.shortcut_hints, "BODY")
        row.should match(/(?:Ctrl\+R|\^R):Run/), "#{v.config_row}: #{row}"
        v.form_move(1)
      end
      seen.uniq.size.should eq(5)
    end
  end

  it "names the run key on RESULTS" do
    with_fuzzer_controller do |ctl, _session|
      finished_results(ctl, [fuzz_result(0), fuzz_result(1)])
      Chrome.status_row(ctl.shortcut_hints, "BODY").should match(/(?:Ctrl\+R|\^R):Run/)
    end
  end
end

# A backend whose every send outlives FuzzerController::QUIESCE_DEADLINE, and that counts
# `close` — the engine's last act once every worker has left, so a count of 0 means the run
# never unwound.
private class OutlivesQuiesceBackend < Gori::Fuzz::Backend
  getter closes = 0

  def initialize(@delay : Time::Span)
  end

  def origin : Gori::Fuzz::Origin
    Gori::Fuzz::Origin.new("http", "h", 80)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    sleep @delay
    head = "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, Bytes.new(0), Gori::Proxy::Codec::Http1.parse_response_head(head), 1_i64)
  end

  def close : Nil
    @closes += 1
  end
end

class Gori::Tui::FuzzerController
  def start_run_with_engine_for_spec(v : FuzzerView, engine : Gori::Fuzz::Engine, total : Int64?) : Nil
    start_run(v, engine, total)
  end
end

describe "FuzzerController#stop_all past QUIESCE_DEADLINE" do
  # Leave project with sweeps whose requests are still out: stop_all drains only until the
  # deadline, then the Runner is gone, yet every in-flight request still reports a result. The
  # tabs share one 256-slot channel, so the second tab's forwarder parked for good behind the
  # first's rows; and 600 results overran the engine's own buffer too, so that engine's workers
  # parked behind ITS forwarder and the keep-alive pool was never closed.
  it "lets every run fiber consume its engine to the end once nothing drains it" do
    with_fuzzer_controller do |ctl, _session|
      runs = [600, 128].map do |payloads|
        ctl.fuzz_from_request("http://h", "GET /?q=§x§ HTTP/1.1\r\nHost: h\r\n\r\n", false, nil)
        cfg = Gori::Fuzz::Config.new(concurrency: payloads)
        gen = Gori::Fuzz::Generator.new(Gori::Fuzz::Template.parse("GET /?q=§a§ HTTP/1.1\r\nHost: h\r\n\r\n"),
          [Gori::Fuzz::PayloadSet.new(Gori::Fuzz::InlineList.new((1..payloads).map(&.to_s)))], cfg)
        backend = OutlivesQuiesceBackend.new(FuzzerController::QUIESCE_DEADLINE + 1.second)
        engine = Gori::Fuzz::Engine.new(gen, Gori::Fuzz::Matcher.new, backend, cfg)
        ctl.start_run_with_engine_for_spec(ctl.current_view.not_nil!, engine, payloads.to_i64)
        {engine, backend}
      end
      sleep 50.milliseconds # every worker is inside its send
      ctl.stop_all
      unwound = ->(e : Gori::Fuzz::Engine, b : OutlivesQuiesceBackend) do
        e.events.closed? && (e.events.@queue.try(&.size) || 0) == 0 && b.closes > 0
      end
      deadline = Time.instant + 10.seconds
      until runs.all? { |e, b| unwound.call(e, b) } || Time.instant >= deadline
        sleep 20.milliseconds
      end
      runs.map { |e, b| {e.events.closed?, e.events.@queue.try(&.size) || 0, b.closes} }
        .should eq([{true, 0, 1}, {true, 0, 1}])
    end
  end
end

private def detach_spec_engine(payloads : Int32, concurrency : Int32, delay : Time::Span) : Gori::Fuzz::Engine
  cfg = Gori::Fuzz::Config.new(concurrency: concurrency)
  gen = Gori::Fuzz::Generator.new(Gori::Fuzz::Template.parse("GET /?q=§a§ HTTP/1.1\r\nHost: h\r\n\r\n"),
    [Gori::Fuzz::PayloadSet.new(Gori::Fuzz::InlineList.new((1..payloads).map(&.to_s)))], cfg)
  Gori::Fuzz::Engine.new(gen, Gori::Fuzz::Matcher.new, OutlivesQuiesceBackend.new(delay), cfg)
end

describe "FuzzerController progress on a sweep faster than the drain" do
  # Progress shared the rows' 256-slot channel and was dropped while that was full, so the
  # header stood at `running 256/2000` for the whole run.
  it "keeps the count moving, and counts every row once" do
    with_fuzzer_controller do |ctl, _session|
      ctl.fuzz_from_request("http://h", "GET /?q=§x§ HTTP/1.1\r\nHost: h\r\n\r\n", false, nil)
      v = ctl.current_view.not_nil!
      ctl.start_run_with_engine_for_spec(v, detach_spec_engine(4000, 8, Time::Span.zero), 4000_i64)
      shown = Set(Int64).new
      deadline = Time.instant + 10.seconds
      while v.running? && Time.instant < deadline
        ctl.drain_events
        shown << v.results_count_label[/running (\d+)\//, 1].to_i64 if v.running?
        sleep 20.milliseconds # both 256-slot buffers are full by the next drain
      end
      v.running?.should be_false
      shown.count { |n| 512 < n < 4000 }.should be >= 2
      v.result_count.should eq(4000)
      v.retained_result_count.should eq(4000)
      job = ctl.@host.as(FakeHost).jobs.overview.find!(&.id.==(v.job_id))
      job.status_line.should contain("4000/4000")
      ctl.stop_all
    end
  end
end

describe "FuzzerController after stop_all" do
  # A key handled in the same tick as the exit reaches the controller after stop_all: a run
  # it starts would have no reader at all.
  it "refuses to start a run" do
    with_fuzzer_controller do |ctl, _session|
      ctl.fuzz_from_request("http://h", "GET /?q=§x§ HTTP/1.1\r\nHost: h\r\n\r\n", false, nil)
      v = ctl.current_view.not_nil!
      ctl.stop_all
      engine = detach_spec_engine(10, 1, 1.millisecond)
      ctl.start_run_with_engine_for_spec(v, engine, 10_i64)
      v.running?.should be_false
      v.engine.should be_nil
      ctl.@host.as(FakeHost).statuses.last.should eq("project is closing")
    end
  end

  it "halts a run whose feed was detached under it" do
    with_fuzzer_controller do |ctl, _session|
      ctl.fuzz_from_request("http://h", "GET /?q=§x§ HTTP/1.1\r\nHost: h\r\n\r\n", false, nil)
      engine = detach_spec_engine(2000, 4, 10.milliseconds) # ~5 s of work
      ctl.start_run_with_engine_for_spec(ctl.current_view.not_nil!, engine, 2000_i64)
      sleep 30.milliseconds
      ctl.@run_feed.detach
      deadline = Time.instant + 2.seconds
      until engine.events.closed? || Time.instant >= deadline
        sleep 10.milliseconds
      end
      engine.stopped?.should be_true
      engine.events.closed?.should be_true
    end
  end
end

# `errors` counts retry attempts; held against the row count it called a run whose retries all
# answered "all N failed".
describe "FuzzerController.done_line — retried rows" do
  it "judges failure on rows that failed, and still prints the attempts as errors" do
    view = FuzzerView.new
    view.load_request("https://h", "GET /?x=1 HTTP/1.1\r\nHost: h\r\n\r\n", false, "")
    view.begin_run(2_i64)
    2.times do |i|
      view.append_result(Gori::Fuzz::Result.new(i.to_i64, ["p#{i}"], nil, 404, 1_i64, 1, 1, 1_i64, nil, false, false, nil))
    end
    view.apply_progress(Gori::Fuzz::Progress.new(2_i64, 2_i64, 0_i64, 2_i64))
    view.finish_run("done")
    FuzzerController.done_line(view, " on GET /", "")
      .should eq({:info, "Fuzzer: 2 sent, 2 errors on GET / — no match rule"})
  end
end

describe "FuzzerController#request_close over marked sub-tabs" do
  it "names the sessions whose runs it deletes" do
    with_fuzzer_controller do |ctl|
      ctl.fuzz_new
      ctl.fuzz_new
      ctl.toggle_subtab_mark(0)
      ctl.request_close
      ctl.@host.as(FakeHost).confirms.last[1].should start_with("Delete 1 sub-tab?\n#{ctl.subtab_labels[0]}\nEvery saved run")
    end
  end
end

describe "FuzzerController.run_notes" do
  view = ->(statuses : Array(Int32)) do
    v = FuzzerView.new
    v.load_request("https://h", "GET /?x=1 HTTP/1.1\r\nHost: h\r\n\r\n", false, "")
    v.begin_run(statuses.size.to_i64)
    statuses.each_with_index do |st, i|
      shape = Gori::Fuzz::Shape.compute(st, nil, nil, false, false, "HTTP/1.1 #{st} X\r\n\r\n".to_slice, Bytes.empty, Gori::Fuzz::Shape::NO_NEEDLES)
      v.append_result(Gori::Fuzz::Result.new(i.to_i64, ["p#{i}"], nil, st, 1_i64, 1, 1, 1_i64, nil, true, false, nil, shape: shape))
    end
    v.finish_run("done")
    v
  end

  it "points a run with no match rule at its response shapes" do
    p = Gori::Fuzz::Progress.new(3_i64, 3_i64, 3_i64, 0_i64)
    FuzzerController.run_notes(view.call([200, 200, 500]), p).should eq(" · 2 shapes: {space:fuzz.group} in RESULTS")
    FuzzerController.run_notes(view.call([200, 200]), p).should eq("")
  end

  it "says how many answers were a rate limit, and how many gRPC prefixes went out stale" do
    p = Gori::Fuzz::Progress.new(3_i64, 3_i64, 3_i64, 0_i64, limited: 2_i64, grpc_stale: 1_i64, grpc_requests: 3_i64)
    FuzzerController.run_notes(view.call([200, 200]), p)
      .should eq(" · 2 rate-limited (429/503), not tested · gRPC length prefix stale on 1 of 3")
  end

  it "names the row that stands far out from the run, and how many calibration hid" do
    slow = Gori::Fuzz::SlowRow.new(42_i64, ["1' AND SLEEP(5)-- -"], 5_000_000_i64, 12_000_i64, false)
    p = Gori::Fuzz::Progress.new(500_i64, 500_i64, 20_i64, 0_i64, calibrated_out: 480_i64, slowest: slow)
    FuzzerController.run_facts(p).should eq(", slowest #42 5.0s (median 12ms), 480 hidden as noise")
    late = Gori::Fuzz::Progress.new(9_i64, 9_i64, 9_i64, 0_i64, slowest: slow.copy_with(timed_out: true))
    FuzzerController.run_facts(late).should eq(", slowest #42 timed out after 5.0s (median 12ms)")
    FuzzerController.run_facts(Gori::Fuzz::Progress.new(9_i64, 9_i64, 9_i64, 0_i64)).should eq("")
  end
end

# Every "+ Add" opened the payload card on List, so a second wordlist or preset was the whole
# walk across the type row again.
describe "FuzzerController#new_set_kind" do
  it "is the last set added, preset included, and List for the List shortcut" do
    with_fuzzer_controller do |_, session|
      host = FakeHost.new(session)
      ctl = FuzzerController.new(host)
      ctl.fuzz_from_request("http://a.invalid", "GET /?x=§1§ HTTP/1.1\r\nHost: a.invalid\r\n\r\n", false, nil)
      view = ctl.current_view.not_nil!
      ctl.new_set_kind.should eq({:list, nil})
      ctl.apply_fuzz_set(view, nil, SetSpec.new(:preset, "xss"))
      ctl.new_set_kind.should eq({:preset, "xss"})
      ctl.apply_fuzz_set(view, 0, SetSpec.list(["a"])) # an edit is not a new set
      ctl.new_set_kind.should eq({:preset, "xss"})
      ctl.fuzz_list_paste
      ctl.new_set_kind.should eq({:list, nil})
      ctl.new_set_kind.should eq({:preset, "xss"})
    end
  end
end

describe "FuzzerController#apply_fuzz_set" do
  it "says so when the card built no set, instead of closing as if it had applied" do
    with_fuzzer_controller do |_, session|
      host = FakeHost.new(session)
      ctl = FuzzerController.new(host)
      ctl.fuzz_from_request("http://a.invalid", "GET /?x=§1§ HTTP/1.1\r\nHost: a.invalid\r\n\r\n", false, nil)
      view = ctl.current_view.not_nil!
      ctl.apply_fuzz_set(view, nil, nil)
      host.statuses.last.should contain("no payload set added")
      view.set_specs.should be_empty
    end
  end
end

# The Params tab's Send to Fuzzer: the row names the parameter, so the tab opens with it marked.
describe "FuzzerController#fuzz_flow with a parameter" do
  it "marks that parameter's value, and opens unmarked when the request has no such name" do
    with_fuzzer_controller do |ctl, session|
      store = session.store
      id = store.insert_flow(Gori::Store::CapturedRequest.new(
        created_at: 1_i64, scheme: "http", host: "h.test", port: 80,
        method: "GET", target: "/s?q=one&page=2", http_version: "HTTP/1.1",
        head: "GET /s?q=one&page=2 HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice,
        body: nil, source: Gori::FlowSource::Kind::Proxy,
        source_surface: Gori::FlowSource::Surface::Tui, source_ref: nil))
      store.flush
      ctl.fuzz_flow(id, param: "page")
      ctl.current_view.not_nil!.template_text.should contain("/s?q=one&page=§2§ ")
      ctl.fuzz_flow(id, param: "absent")
      ctl.current_view.not_nil!.template_text.should contain("/s?q=one&page=2 ")
      ctl.fuzz_flow(id)
      ctl.current_view.not_nil!.template_text.should_not contain("§")
    end
  end
end

describe "FuzzerController — closing marked tabs whose requests are still out" do
  # One wait after the other held the screen for two seconds a tab.
  it "waits for all of them at once" do
    with_fuzzer_controller do |ctl, _session|
      3.times do
        ctl.fuzz_from_request("http://h", "GET /?q=§x§ HTTP/1.1\r\nHost: h\r\n\r\n", false, nil)
        ctl.start_run_with_engine_for_spec(ctl.current_view.not_nil!,
          detach_spec_engine(8, 2, FuzzerController::QUIESCE_DEADLINE + 500.milliseconds), 8_i64)
      end
      sleep 20.milliseconds
      3.times { |i| ctl.toggle_subtab_mark(i) }
      started = Time.instant
      ctl.request_close
      (Time.instant - started).should be < FuzzerController::QUIESCE_DEADLINE * 1.5
      ctl.subtab_labels.should be_empty
      ctl.stop_all
    end
  end
end

# A host with a card up.
private class CardedFuzzHost < FakeHost
  property overlay : Symbol = :none
end

describe "FuzzerController — a peer's edit while a card of the tab is open" do
  # The Payload set card applies by position: the peer's list had moved, and the card's set
  # replaced the one now in its place.
  it "waits until the card is closed" do
    TuiContract.with_session("fuzz-card") do |session|
      config = ->(words : Array(String)) { {"sets" => words.map { |w| {"kind" => "list", "value" => w} }}.to_json }
      template = "GET /?q=§x§ HTTP/1.1\r\nHost: h\r\n\r\n"
      id = session.store.insert_fuzz_session("http://h", template, false, nil, config.call(["a", "b"]), nil, 0)
      host = CardedFuzzHost.new(session)
      ctl = FuzzerController.new(host)
      view = ctl.current_view.not_nil!
      host.overlay = :fuzz_set
      session.store.update_fuzz_session(id, "http://h", template, false, nil, config.call(["new", "a", "b"])).should be_true
      ctl.reconcile
      JSON.parse(view.config_json)["sets"].as_a.size.should eq(2)
      host.overlay = :none
      ctl.reconcile
      JSON.parse(view.config_json)["sets"].as_a.size.should eq(3)
      ctl.stop_all
    end
  end
end

private def probe_page(i : Int32) : Gori::Store::FlowDetail
  rec = Gori::Store::RepeaterRecord.new(0_i64, "http://h", "GET /#{i} HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, false, false,
    nil, 0, "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n".to_slice, "<p>#{i}</p>".to_slice, nil, 1_i64, nil, nil)
  Gori::Probe.detail_from_repeater(rec, sent_at: Time.utc).not_nil!
end

# 512 large pages were scanned in one tick, and no key was read for 0.7 s.
describe "FuzzerController — Probe's share of a tick" do
  it "stops the scan at its time, and says how far it got" do
    with_fuzzer_controller do |_, session|
      pages = Array.new(4) { |i| probe_page(i) }
      session.probe.scan_details(pages, within: Time::Span.zero).should eq(1)
      session.probe.scan_details(pages).should eq(4)
    end
  end

  it "scans the rows left over before it takes more, and loses none" do
    with_fuzzer_controller do |ctl, _|
      ctl.fuzz_new
      view = ctl.current_view.not_nil!
      view.load_request("http://h", "GET /?x=1 HTTP/1.1\r\nHost: h\r\n\r\n", false, "")
      view.begin_run(1_i64)
      ctl.@probe_rows << probe_page(0)
      ctl.@fuzz_events.send({view, Gori::Fuzz::ResultEvent.new(fuzz_result(0)).as(Gori::Fuzz::Event)})
      ctl.drain_events.should be_true
      ctl.@probe_rows.should be_empty
      view.result_count.should eq(0)
      ctl.drain_events.should be_true
      view.result_count.should eq(1)
      view.finish_run("done")
      ctl.stop_all
    end
  end
end
