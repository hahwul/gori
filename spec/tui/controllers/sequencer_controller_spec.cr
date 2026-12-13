require "../../spec_helper"
require "../../support/fake_host"
require "../../support/memory_backend"
require "file_utils"
require "../../support/tui_probes"

include Gori::Tui

private SEQUENCER_CA = File.tempname("gori-sequencer-ca")
Spec.after_suite { FileUtils.rm_rf(SEQUENCER_CA) }

private def with_sequencer_controller(&)
  root = File.tempname("gori-sequencer-ctl")
  Dir.mkdir_p(root)
  project = Gori::ProjectRegistry.new(root).temp("sequencer")
  session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
    Gori::Proxy::Tls::CertAuthority.load_or_create(SEQUENCER_CA), Gori::Verbs.registry, project)
  begin
    yield SequencerController.new(FakeHost.new(session)), session
  ensure
    session.close
    FileUtils.rm_rf(root) if Dir.exists?(root)
  end
end

# A finished 50-sample manual run on SAMPLES. Drains until the run reports done instead of
# trusting one yield to deliver every event.
private def collected_samples(ctl : SequencerController) : SequencerView
  ctl.sequence_from_text((1..50).map { |i| "token_#{i}" }.join("\n"))
  view = ctl.current_view.not_nil!
  100.times do
    Fiber.yield
    ctl.drain_events
    break unless view.running?
  end
  view.@samples.count(&.token).should eq(50)
  view.focus_pane(:samples)
  view
end

private def seq_sample(i : Int32) : Gori::Sequencer::Sample
  Gori::Sequencer::Sample.new(index: i, token: "tok#{i}", status: 200, length: 4,
    duration_us: 1000_i64, error: nil)
end

describe SequencerController do
  it "follows cursor to the tail when draining streamed samples (#1429)" do
    with_sequencer_controller do |ctl, _session|
      tokens = (1..20).map { |i| "token_#{i}" }.join("\n")
      ctl.sequence_from_text(tokens)

      view = ctl.current_view.not_nil!

      # Yield so the background run fiber finishes sending events into the channel
      Fiber.yield

      # Drain the queued events on the main fiber
      ctl.drain_events

      # The cursor should follow to the last sample (index 19 of 20 samples)
      view.@samples.count(&.token).should eq(20)
      view.samples_selected_index.should eq(19)
      view.running?.should be_false
    end
  end

  describe "PgUp/PgDn/Home/End over SAMPLES (#1419)" do
    it "declines them to the Runner's page route and moves the selection there" do
      with_sequencer_controller do |ctl, _session|
        view = collected_samples(ctl)
        view.select_sample_row(25)

        {Termisu::Input::Key::Home, Termisu::Input::Key::End,
         Termisu::Input::Key::PageUp, Termisu::Input::Key::PageDown}.each do |k|
          ctl.handle_body_key(Termisu::Event::Key.new(k)).should be_false
        end

        # The Runner sends Home/End as ±JUMP_ROWS; `samples_move` clamps them.
        ctl.body_scroll(-100_000).should be_true
        view.samples_selected_index.should eq(0)
        ctl.body_scroll(100_000).should be_true
        view.samples_selected_index.should eq(49)
      end
    end

    it "pages by the rows SAMPLES drew last frame" do
      with_sequencer_controller do |ctl, _session|
        view = collected_samples(ctl)
        view.select_sample_row(0)
        ctl.page_rows.should eq(1) # nothing drawn yet

        view.render(Gori::Tui::Screen.new(MemoryBackend.new(80, 40)), Gori::Tui::Rect.new(0, 0, 80, 40), true)
        step = ctl.page_rows.not_nil!
        step.should be > 1
        ctl.body_scroll(step).should be_true
        view.samples_selected_index.should eq(step)
      end
    end

    it "disarms the tail-follow on Home and re-arms it on End, as ↑/↓ do (#1429)" do
      with_sequencer_controller do |ctl, _session|
        view = collected_samples(ctl)
        view.begin_run
        3.times { |i| view.append_sample(seq_sample(i)) }
        view.samples_selected_index.should eq(2) # following

        ctl.body_scroll(-100_000) # Home: off the tail
        view.append_sample(seq_sample(3))
        view.samples_selected_index.should eq(0)

        ctl.body_scroll(100_000) # End: back on the tail
        view.append_sample(seq_sample(4))
        view.samples_selected_index.should eq(4)
      end
    end

    it "leaves the keys to ANALYSIS and DETAIL, whose read panes own them" do
      with_sequencer_controller do |ctl, _session|
        view = collected_samples(ctl)
        view.focus_pane(:analysis)
        ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Home)).should be_true
        ctl.body_scroll(100_000).should be_false
        ctl.page_rows.should be_nil
      end
    end
  end

  # The shell SequencerController shares with MinerController (#1463): the seed's request
  # summary, the empty state, the key tail and the close path.
  describe "the seeded-session shell" do
    it "summarises a seed's request line unclipped, or `request` when there is none" do
      with_sequencer_controller do |ctl, _session|
        path = "/#{"a" * 60}"
        ctl.build_seed_from_request("https://shop.test", "POST #{path} HTTP/1.1\nHost: shop.test\n\n", false, nil)
          .summary.should eq("POST #{path}")
        ctl.build_seed_from_request("https://shop.test", "\n", false, nil).summary.should eq("request")
      end
    end

    it "draws the Sequencer's empty state with no session open" do
      with_sequencer_controller do |ctl, _session|
        backend = MemoryBackend.new(100, 30)
        ctl.render_body(Screen.new(backend), Rect.new(0, 0, 100, 30), :body)
        backend.contains?("no sequencer session").should be_true
      end
    end

    # A bare key no pane takes goes on to the keymap, whose `‹z› — nothing bound here` every
    # other tab shows; only Global's `i` (hold all traffic) and `c` stay here, named the same way.
    it "declines a bare key no pane takes, but keeps Global's i/c and names them" do
      with_sequencer_controller do |ctl, _session|
        view = collected_samples(ctl)
        %i[config samples analysis detail].each do |pane|
          pane == :detail ? view.open_detail : view.focus_pane(pane)
          view.focus.should eq(pane)
          ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerZ, char: 'z')).should be_false
          ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerI, char: 'i')).should be_true
        end
        ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::LowerC, char: 'c')).should be_true # detail
        ctl.@host.as(FakeHost).statuses.last.should start_with("‹c› — nothing bound here")
      end
    end

    # The swallow above ate Global's `help.hotkeys`: `?` opened nothing from this body.
    it "declines `?` to the keymap from every pane" do
      with_sequencer_controller do |ctl, _session|
        view = collected_samples(ctl)
        %i[config samples analysis].each do |pane|
          view.focus_pane(pane)
          ctl.handle_body_key(Termisu::Event::Key.new(Termisu::Input::Key::Slash, char: '?')).should be_false
        end
      end
    end

    # A tab marked clean over a rolled-back UPDATE is no longer locked against reconcile, which
    # then restores the stale row over the operator's reconfigure.
    it "stays dirty when its session UPDATE did not commit" do
      with_sequencer_controller do |_ctl, session|
        req = "GET /token HTTP/1.1\r\nHost: shop.test\r\n\r\n".to_slice
        session.store.insert_sequencer_session("https://shop.test", req, false, nil, "{}", nil, 0).should be > 0
        host = FakeHost.new(session)
        ctl = SequencerController.new(host)
        view = ctl.current_view.not_nil!
        view.append_manual_tokens(["tok"])
        session.store.@db.exec("CREATE TRIGGER block_seq_update BEFORE UPDATE ON sequencer_sessions " \
                               "BEGIN SELECT RAISE(ABORT, 'blocked'); END")
        ctl.save_current
        view.dirty?.should be_true
        host.statuses.last.should contain("NOT saved")

        session.store.@db.exec("DROP TRIGGER block_seq_update")
        ctl.save_current
        view.dirty?.should be_false
      end
    end

    # The reconcile runs under the open card: a peer's close of the session it was opened on
    # moves the selection, and Start must not reconfigure (and restart) the neighbour.
    it "reconfigures the session the card was opened on, not the one current at Start" do
      with_sequencer_controller do |_ctl, session|
        req = "GET /token HTTP/1.1\r\nHost: shop.test\r\n\r\n".to_slice
        session.store.insert_sequencer_session("https://shop.test", req, false, nil, "{}", nil, 0).should be > 0
        gone = session.store.insert_sequencer_session("https://shop.test", req, false, nil, "{}", nil, 1)
        host = FakeHost.new(session)
        ctl = SequencerController.new(host)
        ctl.jump_subtab(1)
        opened_on = ctl.current_view.not_nil!
        neighbour = ctl.view_at(0).not_nil!
        before = neighbour.config_json

        session.store.delete_sequencer_session(gone).should be_true
        ctl.reconcile
        ctl.current_view.should be(neighbour)

        ctl.reconfigure_current(opened_on.config, opened_on)

        host.statuses.last.should eq("that session was closed — nothing reconfigured")
        neighbour.running?.should be_false
        neighbour.config_json.should eq(before)
      end
    end

    it "closes the active session on ^W and lands on the one left" do
      with_sequencer_controller do |_ctl, session|
        req = "GET /token HTTP/1.1\r\nHost: shop.test\r\n\r\n".to_slice
        session.store.insert_sequencer_session("https://shop.test", req, false, nil, "{}", nil, 0).should be > 0
        session.store.insert_sequencer_session("https://shop.test", req, false, nil, "{}", nil, 1).should be > 0
        host = FakeHost.new(session)
        ctl = SequencerController.new(host)
        ctl.jump_subtab(1)
        ctrl_w = Termisu::Event::Key.new(Termisu::Input::Key::LowerW, Termisu::Input::Modifier::Ctrl)
        ctl.handle_body_key(ctrl_w).should be_true
        host.confirms.should eq([{"CLOSE SEQUENCER", "Close sequencing session “GET /token”?\nIts config and collected tokens are discarded."}])
        ctl.subtab_index.should eq(0)
        ctl.subtab_labels.size.should eq(1)
        session.store.sequencer_sessions.size.should eq(1)
        host.statuses.last.should eq("closed (1 open)")
      end
    end
  end

  # With a session the strip is shown and escape stops there (`SeededToolTabs#handle_escape`).
  it "says esc goes to the sub-tabs, where it lands" do
    with_sequencer_controller do |ctl, _session|
      view = collected_samples(ctl)
      {:samples, :analysis, :config}.each do |pane|
        view.focus_pane(pane)
        hint = ctl.footer_text
        hint.should contain("Esc:Strip")
        hint.should_not match(/[^-]esc tabs/)
      end
    end
  end

  # `DoneEvent#stopped` never reached the view, so a stopped collection's standing tally said
  # nothing of the stop (and a capped one read `budget exhausted`).
  it "hands a stop to the view" do
    with_sequencer_controller do |ctl, _session|
      ctl.sequence_from_text((1..50).map { |i| "token_#{i}" }.join("\n"))
      view = ctl.current_view.not_nil!
      ctl.sequence_stop # before the run fiber has sent anything
      100.times do
        Fiber.yield
        ctl.drain_events
        break unless view.running?
      end
      view.running?.should be_false
      view.stopped?.should be_true
    end
  end
end

describe "SequencerController footer on SAMPLES" do
  it "names run or stop, whichever is live, at 80 columns" do
    with_sequencer_controller do |ctl, _session|
      view = collected_samples(ctl)
      view.running?.should be_false
      row = Chrome.status_row(ctl.shortcut_hints, "BODY")
      row.should match(/(?:Ctrl\+R|\^R):Run/)
      row.should_not contain(":Stop")
    end
  end
end

# Every send outlives the moment the spec calls stop_all, so each worker still reports one
# sample after the stop.
private class SlowSequencerBackend < Gori::Fuzz::Backend
  getter closes = 0

  def initialize(@delay : Time::Span)
  end

  def origin : Gori::Fuzz::Origin
    Gori::Fuzz::Origin.new("http", "h", 80)
  end

  def send(bytes : Bytes) : Gori::Repeater::Result
    sleep @delay
    head = "HTTP/1.1 200 OK\r\nSet-Cookie: sid=abc\r\nContent-Length: 0\r\n\r\n".to_slice
    Gori::Repeater::Result.new(head, Bytes.new(0), Gori::Proxy::Codec::Http1.parse_response_head(head), 1_i64)
  end

  def close : Nil
    @closes += 1
  end
end

class Gori::Tui::SequencerController
  def open_running_for_spec(view : SequencerView, engine : Gori::Sequencer::Engine) : Nil
    open_session(view, nil)
    launch_run(view, engine)
  end
end

describe "SequencerController#stop_all with collections in flight" do
  # Leave project: nothing drains @seq_events after stop_all, yet each of these six
  # collections still reports its 50 in-flight samples and a Done. 306 events overran the
  # shared 256-slot channel, and the forwarders behind it parked for good.
  it "lets every run fiber consume its engine to the end once nothing drains it" do
    with_sequencer_controller do |ctl, _session|
      req = "GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
      engines = (1..6).map do
        cfg = Gori::Sequencer::Config.new(goal: 5000, concurrency: Gori::Sequencer::Engine::MAX_CONCURRENCY)
        view = SequencerView.new
        view.load("http://h", req, false, nil, cfg)
        engine = Gori::Sequencer::Engine.new(req, false, SlowSequencerBackend.new(300.milliseconds), cfg)
        ctl.open_running_for_spec(view, engine)
        engine
      end
      sleep 50.milliseconds # every worker is inside its send
      ctl.stop_all
      undelivered = ->(e : Gori::Sequencer::Engine) { e.events.@queue.try(&.size) || 0 }
      deadline = Time.instant + 5.seconds
      until engines.all? { |e| e.events.closed? && undelivered.call(e) == 0 } || Time.instant >= deadline
        sleep 20.milliseconds
      end
      engines.map { |e| {e.events.closed?, undelivered.call(e)} }.should eq([{true, 0}] * 6)
    end
  end
end

private def detach_spec_sequencer(delay : Time::Span) : {SequencerView, Gori::Sequencer::Engine}
  req = "GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice
  cfg = Gori::Sequencer::Config.new(goal: 5000, concurrency: 4)
  view = SequencerView.new
  view.load("http://h", req, false, nil, cfg)
  {view, Gori::Sequencer::Engine.new(req, false, SlowSequencerBackend.new(delay), cfg)}
end

describe "SequencerController after stop_all" do
  # A key handled in the same tick as the exit reaches the controller after stop_all: a
  # collection it starts would have no reader at all, and nothing would ever stop it.
  it "refuses to start a collection" do
    with_sequencer_controller do |ctl, _session|
      ctl.stop_all
      view, engine = detach_spec_sequencer(1.millisecond)
      ctl.open_running_for_spec(view, engine)
      view.running?.should be_false
      view.engine.should be_nil
      ctl.@host.as(FakeHost).statuses.last.should eq("project is closing")
    end
  end

  it "halts a collection whose feed was detached under it" do
    with_sequencer_controller do |ctl, _session|
      view, engine = detach_spec_sequencer(10.milliseconds) # 5000 samples at 4 wide: ~12 s
      ctl.open_running_for_spec(view, engine)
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
