require "../support/tui_contract"
require "../support/tui_probes"

include Gori::Tui

private def with_fuzz_restore_project(session_count : Int32 = 1, &)
  TuiContract.with_session("restore") do |session|
    ids = Array(Int64).new(session_count)
    session_count.times do |i|
      ids << session.store.insert_fuzz_session("https://#{i}.test",
        "GET /#{i}?q=§x§ HTTP/1.1\r\nHost: #{i}.test\r\n\r\n", false, nil,
        %({"mode":"sniper"}), nil, i)
    end
    yield FakeHost.new(session), ids
  end
end

private def seed_saved_fuzz_run(store : Gori::Store, session_id : Int64?, label : String,
                                count : Int32 = 1, status : String = "done",
                                keep : String = "all", stop_idx : Int64? = nil) : Int64
  run = store.insert_fuzz_run(session_id, "https://#{label}.test", "sniper", count.to_i64,
    status: "saving", surface: "tui", keep: keep)
  rows = Array(Gori::Store::FuzzResultWrite).new(count) do |i|
    Gori::Store::FuzzResultWrite.new(i.to_i64, %(["#{label}-#{i}"]), nil, 200 + i,
      label.bytesize.to_i64, 1, 1, 10_i64, nil, true, false, nil,
      "GET /#{label}/#{i} HTTP/1.1\r\n\r\n".to_slice,
      "HTTP/1.1 #{200 + i}\r\n\r\n".to_slice, label.to_slice)
  end
  store.insert_fuzz_results(run, rows).should be_true
  store.finish_fuzz_run(run, count.to_i64, count.to_i64, 0_i64, status, stop_idx: stop_idx).should be_true
  run
end

class Gori::Tui::FuzzerController
  def owned_result_resources_for_spec : {Int32, Int32, Int32}
    {@spool_runs.size, @cancelled_views.size, @workers.size}
  end

  def attach_finished_spool_for_spec(view : Gori::Tui::FuzzerView) : Nil
    run = @spool.start(Gori::Fuzz::SavedRunMeta.new(nil,
      "https://detached.test", "sniper", 0_i64))
    run.finish(0_i64, 0_i64, 0_i64, "done").should be_true
    @spool_runs[view] = run
  end

  def apply_event_for_spec(view : Gori::Tui::FuzzerView, ev : Gori::Fuzz::Event) : Nil
    apply_event(view, ev)
  end

  # A spool that archived `rows` for `view`'s current run and finished it the way the run
  # fiber does (`start_run`'s DoneEvent arm) — the source a Shift-E save copies from.
  def attach_spool_rows_for_spec(view : Gori::Tui::FuzzerView, rows : Array(Gori::Fuzz::Result),
                                 status : String) : Nil
    run = @spool.start(view.saved_run_meta(nil))
    rows.each { |r| run.append(r).should be_true }
    run.finish(rows.size.to_i64, rows.count(&.matched?).to_i64, 0_i64, status).should be_true
    @spool_runs[view] = run
  end
end

private def drain_until(controller : FuzzerController, &done : -> Bool)
  200.times do
    controller.drain_events
    return if done.call
    sleep 1.millisecond
  end
  raise "timed out waiting for fuzz saved-run restore"
end

describe "FuzzerController saved-run restore" do
  it "loads the newest successful run initially and each later session on first selection" do
    with_fuzz_restore_project(2) do |host, sessions|
      seed_saved_fuzz_run(host.session.store, sessions[0], "older")
      latest = seed_saved_fuzz_run(host.session.store, sessions[0], "latest", 2, "error")
      seed_saved_fuzz_run(host.session.store, sessions[0], "partial", 1, "save_failed")
      second = seed_saved_fuzz_run(host.session.store, sessions[1], "second")

      controller = FuzzerController.new(host)
      drain_until(controller) { controller.current_view.not_nil!.saved_run_id == latest }
      first = controller.current_view.not_nil!
      first.result_count.should eq(2)
      first.focus.should eq(:results)
      first.saved_run_id.should eq(latest)

      controller.jump_subtab(1)
      controller.current_view.not_nil!.saved_run_id.should be_nil
      drain_until(controller) { controller.current_view.not_nil!.saved_run_id == second }
      controller.current_view.not_nil!.result_count.should eq(1)

      # Revisiting an already-decided session neither launches another load nor appends rows.
      controller.jump_subtab(0)
      controller.current_view.not_nil!.saved_run_id.should eq(latest)
      controller.current_view.not_nil!.result_count.should eq(2)
      controller.jump_subtab(1)
      controller.current_view.not_nil!.saved_run_id.should eq(second)
      controller.current_view.not_nil!.result_count.should eq(1)
    end
  end

  it "keeps explicit history loading available for an older run" do
    with_fuzz_restore_project do |host, sessions|
      older = seed_saved_fuzz_run(host.session.store, sessions[0], "older")
      latest = seed_saved_fuzz_run(host.session.store, sessions[0], "latest")
      controller = FuzzerController.new(host)
      drain_until(controller) { controller.current_view.not_nil!.saved_run_id == latest }

      controller.load_saved_run(older)
      drain_until(controller) { controller.current_view.not_nil!.saved_run_id == older }
      controller.current_view.not_nil!.result_count.should eq(1)
    end
  end

  # MCP `save_results` and `gori run fuzz save` file runs under no session, and Run history
  # listed the session's own only.
  it "opens a run no session owns in a tab of its own, on the request it sent" do
    with_fuzz_restore_project do |host, sessions|
      store = host.session.store
      own = seed_saved_fuzz_run(store, sessions[0], "own")
      agent = seed_saved_fuzz_run(store, nil, "agent", 3)
      controller = FuzzerController.new(host)
      drain_until(controller) { controller.current_view.not_nil!.saved_run_id == own }
      controller.saved_runs.map(&.id).should eq([agent, own])

      controller.load_saved_run(agent)
      controller.count.should eq(2)
      view = controller.current_view.not_nil!
      drain_until(controller) { view.saved_run_id == agent }
      view.result_count.should eq(3)
      view.target.should eq("https://agent.test")
      view.template_text.should start_with("GET /agent/0 HTTP/1.1")
      controller.view_at(0).not_nil!.saved_run_id.should eq(own) # the tab in front kept its own

      controller.jump_subtab(0)
      controller.load_saved_run(agent) # already open: the same tab again
      controller.count.should eq(2)
      controller.current_view.should eq(view)
      store.get_fuzz_run(agent).not_nil!.session_id.should be_nil

      # The next project open restores the tab without the run. Opening it again reuses that tab.
      controller.save_all
      reopened = FuzzerController.new(host)
      reopened.count.should eq(2)
      reopened.load_saved_run(agent)
      reopened.count.should eq(2)
      drain_until(reopened) { reopened.view_at(1).not_nil!.saved_run_id == agent }
    end
  end

  it "opens one from an empty tab, and refuses one still running" do
    with_fuzz_restore_project(0) do |host, _|
      agent = seed_saved_fuzz_run(host.session.store, nil, "agent")
      running = host.session.store.insert_fuzz_run(nil, "https://agent.test", "sniper", 1_i64,
        status: "running", surface: "mcp")
      controller = FuzzerController.new(host)
      controller.count.should eq(0)
      controller.load_saved_run(running)
      host.statuses.last.should eq("saved fuzz run ##{running} is still running")
      controller.count.should eq(0)
      controller.load_saved_run(agent)
      drain_until(controller) { controller.current_view.try(&.saved_run_id) == agent }
      controller.count.should eq(1)
    end
  end

  it "leaves the restored template alone when no successful run exists" do
    with_fuzz_restore_project do |host, sessions|
      seed_saved_fuzz_run(host.session.store, sessions[0], "partial", 1, "save_failed")
      controller = FuzzerController.new(host)
      5.times { Fiber.yield; controller.drain_events }

      view = controller.current_view.not_nil!
      view.saved_run_id.should be_nil
      view.result_count.should eq(0)
      view.template_text.should contain("GET /0?q=§x§")
    end
  end

  it "restores only the bounded newest window while preserving full run counters" do
    with_fuzz_restore_project do |host, sessions|
      run = seed_saved_fuzz_run(host.session.store, sessions[0], "large", 5_001)
      controller = FuzzerController.new(host)
      drain_until(controller) { controller.current_view.not_nil!.saved_run_id == run }

      view = controller.current_view.not_nil!
      view.result_count.should eq(5_001_i64)
      view.retained_result_count.should eq(Gori::Tui::FuzzerResultWindow::ROW_CAP)
      view.results_windowed?.should be_true
      view.results_count_label.should contain("showing 5000")
      # The shape clusters (#1351) count every stored row, not the restored window.
      view.clusters.rows.should eq(5_001_i64)
      controller.stop_all
    end
  end

  # The row bound above evicts; THIS one projects. A single row past the window's 64 MiB
  # ceiling is kept as bounded metrics — its payload cut to a 64 KiB preview ending in
  # `… [display truncated]` — and `projected?` is the bit that says so. The restore builds its
  # window on a reader fiber and used to hand the VIEW its `rows` rather than the window, so an
  # already-projected row (now small) was silently re-admitted as a full one. Every guard keyed
  # on `result_display_truncated?` then went quiet: the request pane reconstructed from the
  # template — splicing the PREVIEW payload — and `Send to Repeater` seeded those bytes as the
  # request the archive holds in full.
  it "keeps a display-projected row marked as projected after restoring it" do
    with_fuzz_restore_project do |host, sessions|
      store = host.session.store
      # Payload alone past FuzzerResultWindow::BYTE_CAP, so dropping the blobs cannot get the
      # row under the ceiling and `bounded_metrics` is the only way it fits.
      huge = "z" * (Gori::Tui::FuzzerResultWindow::BYTE_CAP + 1_i64).to_i
      run = store.insert_fuzz_run(sessions[0], "https://huge.test", "sniper", 1_i64,
        status: "saving", surface: "tui")
      store.insert_fuzz_results(run, [Gori::Store::FuzzResultWrite.new(0_i64,
        %(["#{huge}"]), nil, 200, 0_i64, 0, 0, 1_i64, nil, true, false, nil)]).should be_true
      store.finish_fuzz_run(run, 1_i64, 1_i64, 0_i64, "done").should be_true

      controller = FuzzerController.new(host)
      drain_until(controller) { controller.current_view.not_nil!.saved_run_id == run }

      view = controller.current_view.not_nil!
      row = view.selected_result.not_nil!
      view.result_display_truncated?(row).should be_true
      # The payload on screen is the preview, so the request must NOT be rebuilt from it.
      view.result_request(row).display_omitted.should be_true
      controller.result_selected?.should be_false
      controller.stop_all
    end
  end

  it "releases cancellation ownership after an explicit tab close" do
    with_fuzz_restore_project do |host, _sessions|
      controller = FuzzerController.new(host)
      controller.close_tab
      controller.count.should eq(0)
      controller.owned_result_resources_for_spec.should eq({0, 0, 0})
      controller.stop_all
    end
  end

  it "releases a finished private spool when a peer deletes the session" do
    with_fuzz_restore_project do |host, sessions|
      controller = FuzzerController.new(host)
      view = controller.current_view.not_nil!
      controller.attach_finished_spool_for_spec(view)
      controller.owned_result_resources_for_spec[0].should eq(1)

      host.session.store.delete_fuzz_session(sessions[0]).should be_true
      controller.reconcile
      controller.count.should eq(0)
      controller.owned_result_resources_for_spec.should eq({0, 0, 0})
      controller.stop_all
    end
  end

  # The restore runs at boot under whatever tab is showing, so its toast landed on History.
  # A tab's run is read from disk, and the operator may be typing by the time it lands: the rest
  # of the word then ran as RESULTS and Global keys, and its `c` stopped capture.
  it "takes the focus only when the operator has not moved since it began" do
    {"typing" => ->(v : FuzzerView) { v.focus_pane(:template); v.enter_template_insert!; nil }, "moved" => ->(v : FuzzerView) { v.focus_pane(:config); nil },
     "still" => ->(_v : FuzzerView) { nil }}.each do |what, act|
      with_fuzz_restore_project do |host, sessions|
        run = seed_saved_fuzz_run(host.session.store, sessions[0], "late")
        controller = FuzzerController.new(host)
        view = controller.current_view.not_nil!
        act.call(view)
        before = view.focus
        drain_until(controller) { view.saved_run_id == run }
        view.focus.should eq(what == "still" ? :results : before), what
        view.result_count.should eq(1)
        controller.stop_all
      end
    end
  end

  it "restores the latest saved run without a status toast" do
    with_fuzz_restore_project do |host, sessions|
      run = seed_saved_fuzz_run(host.session.store, sessions[0], "quiet")
      controller = FuzzerController.new(host)
      drain_until(controller) { controller.current_view.not_nil!.saved_run_id == run }
      host.statuses.none?(&.includes?("loaded fuzz run")).should be_true
      controller.stop_all
    end
  end

  it "drops an automatic load completion after the view generation changes" do
    with_fuzz_restore_project do |host, sessions|
      seed_saved_fuzz_run(host.session.store, sessions[0], "old")
      controller = FuzzerController.new(host)
      view = controller.current_view.not_nil!
      view.reserve_result_load
      20.times { Fiber.yield; controller.drain_events }

      view.saved_run_id.should be_nil
      view.result_count.should eq(0)
    end
  end

  # `archive_failed?` shipped with no reader anywhere. The spool's failure was announced once,
  # on the run-start status line, and the completion toast overwrote it — after which a sweep
  # that can never be saved looked exactly like one that can, and the only difference left was
  # a ⇧E that quietly did nothing. The pane's own count line is where that belongs.
  it "says on the results line that a run has no archive to save" do
    with_fuzz_restore_project do |host, _sessions|
      controller = FuzzerController.new(host)
      view = controller.current_view.not_nil!
      view.begin_run(1_i64)
      view.append_result(Gori::Fuzz::Result.new(0_i64, ["p"], nil, 200, 1_i64, 1, 1,
        1_i64, nil, true, false, nil))

      view.finish_run("done", archive_ready: true)
      view.archive_failed?.should be_false
      view.results_count_label.should_not contain("archive")

      view.finish_run("done", archive_ready: false)
      view.archive_failed?.should be_true
      view.results_count_label.should contain("archive unavailable")
      # …and the footer must not offer the key that cannot fire on it.
      view.focus_pane(:results)
      view.results_saveable?.should be_false
      controller.footer_text.should_not contain(":Save")
      controller.stop_all
    end
  end

  # An unavailable verb is never dispatched, so a footer that names ⇧E in a state the gate
  # refuses promises a key that does NOTHING — no dialog, no status line. That is every state
  # but one: a finished, non-empty, not-yet-saved run. It was worst right after a save and
  # right after a restore, where the pane already says `saved #N` and the key still looked live.
  it "names ⇧E only while the save verb would actually fire" do
    with_fuzz_restore_project do |host, sessions|
      controller = FuzzerController.new(host)
      view = controller.current_view.not_nil!
      view.focus_pane(:results)

      # No results yet — nothing to save.
      view.results_saveable?.should be_false
      controller.footer_text.should_not contain(":Save")

      view.begin_run(1_i64)
      view.append_result(Gori::Fuzz::Result.new(0_i64, ["p"], nil, 200, 1_i64, 1, 1,
        1_i64, nil, true, false, nil))
      view.finish_run("done")
      view.results_saveable?.should be_true
      controller.footer_text.should contain(":Save")

      run = seed_saved_fuzz_run(host.session.store, sessions[0], "done-already")
      controller.load_saved_run(run, replace_unsaved: true)
      drain_until(controller) { view.saved_run_id == run }
      view.results_saveable?.should be_false
      controller.footer_text.should_not contain(":Save")
      controller.stop_all
    end
  end

  it "restores the stop row of a condition_met run (#1270)" do
    with_fuzz_restore_project do |host, sessions|
      run = seed_saved_fuzz_run(host.session.store, sessions[0], "stopped-early", 3,
        "condition_met", stop_idx: 1_i64)
      controller = FuzzerController.new(host)
      drain_until(controller) { controller.current_view.not_nil!.saved_run_id == run }
      view = controller.current_view.not_nil!
      view.run_stop_idx.should eq(1_i64)
      view.results_count_label.should contain("stop #1")
      view.selected_result.not_nil!.index.should eq(0_i64)
      view.stop_row?(view.selected_result.not_nil!).should be_false
      controller.stop_all
    end
  end

  it "keeps the live run's stop row off its DoneEvent (#1270)" do
    with_fuzz_restore_project do |host, _|
      controller = FuzzerController.new(host)
      view = controller.current_view.not_nil!
      view.begin_run(3_i64)
      2.times do |i|
        view.append_result(Gori::Fuzz::Result.new(i.to_i64, ["p#{i}"], nil, 200, 1_i64, 1, 1,
          1_i64, nil, true, false, nil))
      end
      progress = Gori::Fuzz::Progress.new(2_i64, 3_i64, 2_i64, 0_i64)
      controller.apply_event_for_spec(view, Gori::Fuzz::DoneEvent.new(progress, true,
        "reached 2 matches on result 1 after 2 sent", 1_i64))
      view.running?.should be_false
      view.run_stop_idx.should eq(1_i64)
      view.results_count_label.should contain("stop #1")
      controller.stop_all
    end
  end

  it "carries the stop row across a Shift-E save into the permanent run (#1270)" do
    with_fuzz_restore_project do |host, sessions|
      controller = FuzzerController.new(host)
      view = controller.current_view.not_nil!
      rows = (0...3).map do |i|
        Gori::Fuzz::Result.new(i.to_i64, ["p#{i}"], nil, 200, 1_i64, 1, 1, 1_i64, nil,
          i == 1, false, nil)
      end
      view.begin_run(3_i64)
      rows.each { |r| view.append_result(r) }
      controller.attach_spool_rows_for_spec(view, rows, "condition_met")
      view.finish_run("condition_met", stop_idx: 1_i64)

      controller.fuzz_save_results
      drain_until(controller) { !view.saved_run_id.nil? }
      saved = host.session.store.get_fuzz_run(view.saved_run_id.not_nil!).not_nil!
      saved.status.should eq("condition_met")
      saved.stop_idx.should eq(1_i64)
      saved.session_id.should eq(sessions[0])
      controller.stop_all
    end
  end

  it "restores run_keep from the saved run record" do
    with_fuzz_restore_project do |host, sessions|
      run = seed_saved_fuzz_run(host.session.store, sessions[0], "keep-interesting", keep: "interesting")
      controller = FuzzerController.new(host)
      drain_until(controller) { controller.current_view.not_nil!.saved_run_id == run }
      view = controller.current_view.not_nil!
      view.run_keep.should eq(Gori::Fuzz::Keep::Interesting)
      controller.stop_all
    end
  end
end
