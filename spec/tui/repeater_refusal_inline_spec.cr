require "../spec_helper"
require "../support/fake_host"
require "../support/memory_backend"
require "file_utils"

include Gori::Tui

# A REFUSED repeater send used to be handed to the same channel a background send fiber uses:
#
#     results.send({view, Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, reason)})
#
# — a bare, BLOCKING `Channel#send` made from the UI fiber, into an 8-slot buffer whose only
# CONSUMER is that same fiber. `Runner#drain_results` runs only after `drain_burst`, which
# handles up to `CHAR_DRAIN_CAP` (65_536) coalesceable events before returning, and Enter IS
# coalesceable (it carries `char: '\r'`). So a ninth refusal inside one input burst parked the
# whole TUI inside `Channel#send`: no input, no render, no drain, terminal left in raw/alt mode
# — while the proxy kept capturing on other fibers, so the process still looked alive. The
# trigger is ordinary: a tab whose target is refused (Sandbox on, or an EXCLUDE rule) plus a
# ten-line paste into the response pane, since `PasteNewline` drops only the LF of each CR-LF
# pair. The refusal path also returns BEFORE `view.inflight = true`, so the one-in-flight guard
# never engaged and every Enter re-entered the send.
#
# The asymmetry was the proof of intent: the three BACKGROUND sends beside these already used
# `select/when…/else` with "drop the late result instead of blocking this fiber forever". Only
# the three UI-fiber refusals were bare.
#
# The fix applies the refusal INLINE (`RepeaterController#apply_refusal`) — it never left the
# fiber that owns view state, so the channel round-trip bought nothing and cost the deadlock.
# Dropping it under `select/else` would have been the wrong trade the other way: a late result
# is redundant, a refusal is the operator's only proof the send did not happen.

# The CA is the one slow part of standing a Session up (a root keypair), and it is pure
# infrastructure here — no example asserts anything about it — so it is built once.
private CA_ROOT = File.tempname("gori-refusal-ca")
Spec.after_suite { FileUtils.rm_rf(CA_ROOT) }

private def shared_ca : Gori::Proxy::Tls::CertAuthority
  Gori::Proxy::Tls::CertAuthority.load_or_create(CA_ROOT)
end

# A real Session (store + scope + config + host overrides are all read by `repeater_plan`)
# with SANDBOX ON, one seeded repeater tab, and a controller over it. Sandbox is what makes
# every send refuse without a socket: `Outbound.interactive` waives the up-front gate but the
# per-send hard gate still answers `blocked by sandbox (out of scope)`.
private def with_refused_tab(request : String, target : String = "http://127.0.0.1:9/", tabs : Int32 = 1, &)
  root = File.tempname("gori-refusal")
  Dir.mkdir_p(root)
  project = Gori::ProjectRegistry.new(root).temp("refusal")
  session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
    shared_ca, Gori::Verbs.registry, project)
  begin
    session.scope.enable_sandbox
    # Seeded through the store, then read back by the controller's constructor — the same path
    # a reopened project takes, so no test-only tab-creation seam is needed.
    tabs.times { |i| session.store.insert_repeater(target, request.to_slice, false, true, nil, i) }
    host = FakeHost.new(session, :repeater)
    yield RepeaterController.new(host), host
  ensure
    session.close
    FileUtils.rm_rf(root) if Dir.exists?(root)
  end
end

# What the operator actually sees in the RESPONSE pane, which is the whole point of applying a
# refusal to the view at all.
private def response_pane(view : RepeaterView) : String
  view.focus_pane(:response)
  backend = MemoryBackend.new(120, 24)
  view.render(Screen.new(backend), Rect.new(0, 0, 120, 24))
  (0...24).map { |y| backend.row(y) }.join("\n")
end

private PLAIN_REQUEST = "GET /refused HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
private WS_REQUEST    = "GET /socket HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" \
                        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"

# Ten Enters is a ten-line paste; twelve is comfortably past the 8-slot buffer either way. The
# whole drive runs on its own fiber behind a timeout, because the defect this guards is a
# fiber that never returns — an unguarded example would hang the suite instead of failing it.
private def drive_sends_within(n : Int32, seconds : Int32 = 10, &block : -> Nil) : Nil
  done = Channel(Nil).new(1)
  spawn do
    n.times { block.call }
    done.send(nil)
  end
  receive_within(done, seconds, "#{n} refused sends to return (the UI fiber is parked in Channel#send)")
end

describe "Gori::Tui::RepeaterController — a refused send never blocks the UI fiber" do
  it "applies the refusal to the view immediately, without waiting for a drain" do
    # The precise behavioural statement of the fix, and the one that fails CLEANLY (not by
    # hanging) against the old code: the refusal is on the view before drain_results is ever
    # called, because it never went near a channel.
    with_refused_tab(PLAIN_REQUEST) do |controller, host|
      view = controller.current_view.not_nil!
      response_pane(view).should_not contain("sandbox")

      controller.repeater_send

      response_pane(view).should contain("blocked by sandbox")
      host.statuses.last.should contain("blocked by sandbox")
    end
  end

  it "still tells the shell a response pane changed, so ^F hits and the frame are refreshed" do
    # The one thing the channel hand-off did for us: a true `drain_results` is what makes the
    # Runner re-run `search_recompute` and mark the frame dirty. Inline application reports it
    # through the same return value, and reports it exactly once.
    with_refused_tab(PLAIN_REQUEST) do |controller, _|
      controller.drain_results.should be_false # nothing has happened yet
      controller.repeater_send
      controller.drain_results.should be_true  # the inline refusal is announced…
      controller.drain_results.should be_false # …and not re-announced forever
    end
  end

  it "survives 12 refusals in one input burst — the 8-slot buffer used to park the UI fiber on the 9th" do
    with_refused_tab(PLAIN_REQUEST) do |controller, host|
      # No drain between sends, exactly like a burst: `drain_results` runs only after
      # `drain_burst` has handled the WHOLE run of Enters.
      drive_sends_within(12) { controller.repeater_send }

      host.statuses.size.should eq(12)
      host.statuses.each(&.should(contain("blocked by sandbox")))
      response_pane(controller.current_view.not_nil!).should contain("blocked by sandbox")
    end
  end

  it "survives 12 refused WebSocket sends — the same bare send guarded @ws_results" do
    with_refused_tab(WS_REQUEST, target: "ws://127.0.0.1:9/socket") do |controller, host|
      controller.current_view.not_nil!.ws_mode?.should be_true # else this drives the HTTP path
      drive_sends_within(12) { controller.repeater_send }

      host.statuses.size.should eq(12)
      host.statuses.each(&.should(contain("ws repeater:")))
    end
  end

  it "survives 12 refused group sends, which never reach a channel either" do
    with_refused_tab(PLAIN_REQUEST, tabs: 2) do |controller, host|
      controller.toggle_subtab_mark(0)
      controller.toggle_subtab_mark(1)
      host.send_mode = RepeaterSendCard::Mode::AtOnce
      drive_sends_within(12) { controller.repeater_send }

      host.statuses.size.should eq(12)
      host.statuses.each(&.should(match(/at once: .*blocked by sandbox.*nothing was sent/)))
      controller.any_inflight?.should be_false
    end
  end

  it "leaves the tab re-sendable — a refusal is not an in-flight send" do
    # The refusal path deliberately does NOT set `view.inflight`: nothing is on the wire and no
    # `ensure` would ever clear the flag. With the send applied inline, each re-entered Enter
    # does bounded work and enqueues nothing, so re-entrancy is no longer a freeze vector.
    with_refused_tab(PLAIN_REQUEST) do |controller, host|
      controller.repeater_send
      controller.any_inflight?.should be_false
      controller.repeater_send
      host.statuses.size.should eq(2) # not "repeater already in flight…"
      host.statuses.last.should contain("blocked by sandbox")
    end
  end
end

describe "Gori::Tui::RepeaterController — a refused group" do
  # A Sandbox-blocked pair once ran every timing iteration refused and ended "inconclusive — no
  # pair had both responses", with the reason nowhere on screen.
  it "dims every mode but Separately, with the reason, and never asks for the pairs" do
    with_refused_tab(PLAIN_REQUEST, tabs: 2) do |controller, host|
      controller.toggle_subtab_mark(0)
      controller.toggle_subtab_mark(1)

      host.send_mode = RepeaterSendCard::Mode::Timing
      controller.repeater_send
      separately, *rest = host.send_cards.last.rows
      separately.blocker.should be_nil
      rest.each(&.blocker.to_s.should(contain("blocked by sandbox")))
      host.timing_subjects.should be_empty
      host.statuses.last.should contain("timing: blocked by sandbox")
      controller.any_inflight?.should be_false
    end
  end
end

describe "Gori::Tui::RepeaterController — minimize stop seam wiring" do
  # `Repeater::Minimize::Stop` is exercised against the engine in
  # repeater_minimize_stop_spec.cr; these two assert that the controller's exit paths still do
  # the job bookkeeping they always did, now that they also stop the run. With no minimize
  # running both are no-ops, which is the contract the Runner's unwind relies on.
  it "stop_all is a no-op with no minimize running" do
    with_refused_tab(PLAIN_REQUEST) do |controller, _|
      controller.stop_all
      controller.stop_all # idempotent — leave-project then quit
    end
  end

  it "^W closes the tab with no minimize running" do
    with_refused_tab(PLAIN_REQUEST) do |controller, _|
      controller.count.should eq(1)
      controller.request_close # FakeHost#confirm runs the action straight through
      controller.count.should eq(0)
      controller.empty?.should be_true
    end
  end
end

class Gori::Tui::RepeaterController
  def apply_minimize_report_for_spec(report : Gori::Repeater::Minimize::Report) : Nil
    apply_minimize_report(@repeaters.first, report)
  end
end

describe "Gori::Tui::RepeaterController — a minimize whose probes sent a $BIND as text" do
  it "says so and leaves the request alone, where a proven one is installed" do
    with_refused_tab(PLAIN_REQUEST) do |controller, host|
      view = controller.current_view.should_not be_nil
      before = view.request_text
      report = Gori::Repeater::Minimize::Report.new(
        minimized_text: "GET / HTTP/1.1\r\nHost: h\r\n\r\n",
        removed: [Gori::Repeater::Minimize::Removed.new(Gori::Repeater::Minimize::Kind::Cookie, "sid")],
        sends: 4, aborted: false, note: "removed 1", sent_as_text: ["$BIND.SESS (nothing has bound it yet)"])
      controller.apply_minimize_report_for_spec(report)
      view.request_text.should eq(before)
      host.statuses.last.should start_with("not applied: $BIND.SESS (nothing has bound it yet) went out as text")

      controller.apply_minimize_report_for_spec(report.copy_with(sent_as_text: [] of String))
      view.request_text.should_not eq(before)
      host.statuses.last.should eq("removed 1")
    end
  end
end

# The other end of the same controller: an EXIT path, sharing the Session + FakeHost harness
# above (a save touches no socket, so the sandbox this file leaves on is irrelevant here).
#
# #210: the three repeater-metadata store writes ran through `exec_task`, whose Int64 reply is
# `last_insert_rowid` and so says nothing about an UPDATE/DELETE — see
# spec/commit_confirmation_spec.cr for the answer itself. `save_current_repeater` cleared the
# tab's dirty flag regardless, and `update_repeater_ws_messages` opens with
# `DELETE FROM ws_messages`: a rolled-back batch leaves the session on its PREVIOUS frames, so
# marking the tab clean loses the authored ones outright. It runs on EVERY path that leaves the
# editor (`Runner`'s pane/tab/subtab changes, the palette, close), so there is no later save to
# retry from — which is why the dirty flag has to survive rather than the status line alone.
describe "Gori::Tui::RepeaterController#save_current_repeater — a frame write that did not commit" do
  it "leaves the WS tab dirty and says so" do
    with_refused_tab(WS_REQUEST, target: "ws://127.0.0.1:9/socket") do |controller, host|
      view = controller.current_view.should_not be_nil
      view.ws_content?.should be_true # else this drives the plain-HTTP branch, which has no frames

      view.replace_request(view.request_text) # an edit that leaves the bytes as they were
      host.session.store.close                # the batch carrying this save rolls back

      controller.save_current_repeater

      view.dirty?.should be_true
      host.statuses.last.should contain("NOT saved")
      host.statuses.last.should contain("the next save retries")
    end
  end

  it "still clears the flag when the write DID commit" do
    # The complement: the guard keys on the store's answer, not on "the tab holds frames" —
    # an editor that could never go clean would re-write on every keystroke's pane change.
    with_refused_tab(WS_REQUEST, target: "ws://127.0.0.1:9/socket") do |controller, _|
      view = controller.current_view.should_not be_nil
      view.replace_request(view.request_text) # an edit that leaves the bytes as they were
      controller.save_current_repeater
      view.dirty?.should be_false
    end
  end
end

# An origin that counts requests and answers each after `delay`, so "is the run still sending?"
# is observable between two reads of the counter.
private class TimingCountingOrigin
  getter hits = Atomic(Int32).new(0)
  getter port : Int32

  def initialize(@delay : Time::Span)
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.local_address.port
    spawn do
      while c = (@server.accept? rescue nil)
        spawn_with(c) do |conn|
          while Gori::Proxy::Codec::Http1.read_head(conn)
            @hits.add(1)
            sleep @delay
            conn << "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"
            conn.flush
          end
        rescue
        ensure
          conn.close rescue nil
        end
      end
    end
  end

  def close : Nil
    @server.close rescue nil
  end
end

# Two marked tabs against a live origin, sandbox OFF, and a timing run already sending.
private def with_timing_run(pairs : Int32, *, expect_running : Bool = true, &)
  origin = TimingCountingOrigin.new(10.milliseconds)
  root = File.tempname("gori-timing-run")
  Dir.mkdir_p(root)
  project = Gori::ProjectRegistry.new(root).temp("timing")
  session = Gori::Session.open(Gori::Config.new(listen: "127.0.0.1", port: 0),
    shared_ca, Gori::Verbs.registry, project)
  begin
    3.times do |i|
      req = "GET /t#{i} HTTP/1.1\r\nHost: 127.0.0.1:#{origin.port}\r\n\r\n"
      session.store.insert_repeater("http://127.0.0.1:#{origin.port}/", req.to_slice, false, true, nil, i)
    end
    host = FakeHost.new(session, :repeater)
    controller = RepeaterController.new(host)
    controller.toggle_subtab_mark(0)
    controller.toggle_subtab_mark(1)
    host.send_mode = RepeaterSendCard::Mode::Timing
    host.timing_pairs = pairs
    controller.repeater_send
    sleep 100.milliseconds
    controller.timing_running?.should be_true if expect_running
    yield controller, host, origin
  ensure
    origin.close
    session.close
    FileUtils.rm_rf(root) if Dir.exists?(root)
  end
end

private def requests_after(origin : TimingCountingOrigin, wait : Time::Span = 400.milliseconds) : Int32
  before = origin.hits.get
  sleep wait
  origin.hits.get - before
end

describe "Gori::Tui::RepeaterController — stopping a timing run" do
  # The flag the fiber polled was an `Atomic(Bool)`, a struct, so the fiber held its own copy and
  # esc changed nothing: every remaining pair still went out under "timing: cancelling…".
  it "stops sending once esc cancels it" do
    with_timing_run(200) do |controller, host, origin|
      controller.cancel_timing
      host.statuses.last.should contain("cancelling")
      sleep 60.milliseconds # the pair in flight finishes
      requests_after(origin).should eq(0)
    end
  end

  it "stops sending when the project is left" do
    with_timing_run(200) do |controller, _, origin|
      controller.stop_all
      sleep 60.milliseconds
      requests_after(origin).should eq(0)
    end
  end

  # Closing a sub-tab stopped the run only when it was the pair's anchor (A); closing B left the
  # fiber sending the closed tab's request.
  it "stops sending when either sub-tab of the pair is closed" do
    with_timing_run(200) do |controller, _, origin|
      controller.jump_subtab(1)
      controller.request_close
      sleep 60.milliseconds
      requests_after(origin).should eq(0)
    end
  end

  # A finished run's report, drained after the next run began, cleared the lock of that next run.
  it "keeps a new run locked when the previous run's report is drained after it starts" do
    with_timing_run(2, expect_running: false) do |controller, host, _|
      deadline = Time.instant + 10.seconds
      while controller.timing_running?
        raise "first run never finished" if Time.instant > deadline
        sleep 20.milliseconds
      end
      host.timing_pairs = 200
      controller.repeater_send
      controller.drain_results # the FIRST run's report
      controller.timing_running?.should be_true
      controller.cancel_timing
    end
  end

  # A second pair started beside the first; whichever finished first cleared the one-run lock.
  it "refuses a second run while one is in flight" do
    with_timing_run(200) do |controller, host, _|
      controller.toggle_subtab_mark(0)
      controller.toggle_subtab_mark(2)
      controller.repeater_send
      host.send_cards.last.rows.last.blocker.should eq("a run is already in flight")
      host.statuses.last.should contain("already in flight") # picked behind the card's back
      controller.cancel_timing
    end
  end
end
