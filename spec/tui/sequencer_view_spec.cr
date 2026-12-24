require "../spec_helper"
require "socket"
require "../support/memory_backend"

private alias Q = Gori::Sequencer

# The Sequencer tab's own option gathering: view state → `Sequencer::PlanOptions` →
# `Plan.build`. `spec/sequencer/plan_spec.cr` covers the builder; what can only be checked
# HERE is the mapping — the TUI arm of #367 was exactly a surface that assembled a correct
# plan out of incomplete options, and a builder-level spec cannot see that.

# One-shot loopback HTTP responder; returns {server, port}. The caller closes the server.
private def loopback_responder(reply : String) : {TCPServer, Int32}
  server = TCPServer.new("127.0.0.1", 0)
  port = server.local_address.port
  spawn do
    if conn = server.accept?
      while (line = conn.gets("\r\n", chomp: true)) && !line.empty?
      end
      conn << reply
      conn.flush rescue nil
      conn.close rescue nil
    end
  end
  {server, port}
end

private def drain(engine : Q::Engine) : Array(Q::Sample)
  samples = [] of Q::Sample
  engine.run { |ev| samples << ev.sample if ev.is_a?(Q::SampleEvent) }
  samples
end

private def live_view(target : String, request : String) : Gori::Tui::SequencerView
  view = Gori::Tui::SequencerView.new
  cfg = Q::Config.new(mode: Q::Mode::LiveReplay, token_loc: Q::TokenLoc.cookie("SID"),
    goal: 1, concurrency: 1)
  cfg.retries = 0
  cfg.timeout = 5.seconds
  view.load(target, request.to_slice, false, nil, cfg)
  view
end

describe Gori::Tui::SequencerView do
  describe "#build_engine host overrides (#367)" do
    it "dials the project's override IP, and cannot reach the host without it" do
      # A/B over ONE responder on ONE port where the `overrides` ARGUMENT is the only
      # difference. Before #367 every TUI workbench tool passed nil here while
      # `gori run sequence` pinned the override, so the same request from the two surfaces
      # went to two different machines with nothing in the UI to say so.
      req = "GET /token HTTP/1.1\r\nHost: nonexistent.invalid\r\nConnection: close\r\n\r\n"
      server, port = loopback_responder("HTTP/1.1 200 OK\r\nSet-Cookie: SID=tok9; Path=/\r\nContent-Length: 2\r\n\r\nhi")
      begin
        with_store do |store|
          ov = Gori::HostOverrides.load(store)
          ov.add("nonexistent.invalid", "127.0.0.1").should be_true
          scope = Gori::Scope.load(store)

          # Nil first, so the one-shot responder is still unclaimed for the override run.
          engine, err = live_view("http://nonexistent.invalid:#{port}", req).build_engine(false, scope, nil)
          err.should be_nil
          unpinned = drain(engine.not_nil!)
          unpinned.should_not be_empty # a vacuous none? over zero samples proves nothing
          unpinned.none?(&.token).should be_true

          engine, err = live_view("http://nonexistent.invalid:#{port}", req).build_engine(false, scope, ov)
          err.should be_nil
          pinned = drain(engine.not_nil!)
          pinned.size.should eq(1)
          pinned[0].token.should eq("tok9")
        end
      ensure
        server.close
      end
    end
  end

  describe "#build_engine refusals" do
    it "words every PlanError reason in the tab's own vocabulary" do
      with_store do |store|
        scope = Gori::Scope.load(store)
        req = "GET / HTTP/1.1\r\nHost: t.test\r\n\r\n"

        # NoTarget / BadTarget — one hint covers both (the tab has one target field).
        engine, err = live_view("", req).build_engine(true, scope, nil)
        engine.should be_nil
        err.should eq("invalid target — use scheme://host[:port]/path")
        engine, err = live_view("::::", req).build_engine(true, scope, nil)
        engine.should be_nil
        err.should eq("invalid target — use scheme://host[:port]/path")

        # NoTokenLoc — names the config overlay, not a CLI flag.
        view = Gori::Tui::SequencerView.new
        view.load("http://t.test", req.to_slice, false, nil,
          Q::Config.new(mode: Q::Mode::LiveReplay, token_loc: Q::TokenLoc.cookie(" ")))
        engine, err = view.build_engine(true, scope, nil)
        engine.should be_nil
        err.should eq("set a token location first")

        # BadTokenLoc — a range typo is not a missing location, and saying it is sends the
        # operator to the wrong row (the overlay's `invalid_hint` says the same sentence).
        view = Gori::Tui::SequencerView.new
        view.load("http://t.test", req.to_slice, false, nil,
          Q::Config.new(mode: Q::Mode::LiveReplay,
            token_loc: Q::TokenLoc.new(Gori::ExtractKind::Position, "", 40, 8)))
        engine, err = view.build_engine(true, scope, nil)
        engine.should be_nil
        err.should eq("set a byte range as A:B (A 0 or more, B greater than A)")

        # NoTokens — the manual-paste wording.
        view = Gori::Tui::SequencerView.new
        view.load("", Bytes.empty, false, nil,
          Q::Config.new(mode: Q::Mode::Manual, manual_tokens: ["", ""]))
        engine, err = view.build_engine(true, scope, nil)
        engine.should be_nil
        err.should eq("no tokens to analyze — paste some first")
      end
    end
  end

  # The progress denominator. `Config#goal` is the LIVE-replay half only — a manual session
  # leaves it at its 500 default because the overlay's samples cycler never applies to a
  # paste — so the terminal `DoneEvent` apply, which has no goal of its own to read, used to
  # relabel a finished 30-token analysis "30/500" over a 6%-full bar.
  describe "#progress_goal" do
    it "counts the non-blank pasted tokens in manual mode, not the live goal" do
      view = Gori::Tui::SequencerView.new
      cfg = Q::Config.new(mode: Q::Mode::Manual, manual_tokens: ["aa", "", "bb", "cc"])
      cfg.goal.should eq(500) # the untouched live-replay default this used to report
      view.load("", Bytes.empty, false, nil, cfg)
      view.progress_goal.should eq(3)
    end

    it "is the collection goal in live replay" do
      view = Gori::Tui::SequencerView.new
      view.load("http://t.test", "GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, false, nil,
        Q::Config.new(mode: Q::Mode::LiveReplay, token_loc: Q::TokenLoc.cookie("SID"), goal: 250))
      view.progress_goal.should eq(250)
    end
  end

  describe "#build_engine manual mode" do
    it "returns an analyse-only engine that replays the pasted tokens and sends nothing" do
      with_store do |store|
        scope = Gori::Scope.load(store)
        view = Gori::Tui::SequencerView.new
        # A manual session keeps the seed's target and descriptor; neither may turn an
        # offline analysis into a send, and there is no sender for it to use if it tried.
        view.load("http://nonexistent.invalid:1", "GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice,
          false, nil, Q::Config.new(mode: Q::Mode::Manual, manual_tokens: ["aa", "", "bb"]))
        engine, err = view.build_engine(true, scope, nil)
        err.should be_nil
        drain(engine.not_nil!).map(&.token).should eq(["aa", "bb"])
      end
    end
  end

  # The report SUBJECT: what an exported file and an Issue promoted from the same verdict say
  # the run was about. Both renderings read it from here, so a mapping bug would make the two
  # describe the run differently — the one thing having a single renderer is meant to prevent.
  describe "#subject / #target_host" do
    it "names the live-replay origin, the descriptor and the operator's session name" do
      view = Gori::Tui::SequencerView.new
      cfg = Q::Config.new(token_loc: Q::TokenLoc.cookie("SID"))
      view.load("http://example.com:8080", "GET / HTTP/1.1\r\nHost: h\r\n\r\n".to_slice, false, nil, cfg)
      view.name = "  login  " # trimmed, so an all-blank name does not become a blank row
      subject = view.subject
      subject.descriptor.should eq("cookie \"SID\"")
      subject.origin.should eq("http://example.com:8080")
      subject.mode.should eq("live replay")
      subject.session.should eq("login")
      view.target_host.should eq("example.com")
    end

    it "carries no origin or host for a manual paste" do
      view = Gori::Tui::SequencerView.new
      cfg = Q::Config.new(mode: Q::Mode::Manual, token_loc: Q::TokenLoc.cookie("SID"),
        manual_tokens: ["aa"])
      # A manual session still holds the seed's target; the subject must not claim the run
      # reached it, and `insert_issue` must get a nil host rather than an unvisited one.
      view.load("http://example.com:8080", Bytes.empty, false, nil, cfg)
      view.subject.origin.should be_nil
      view.subject.mode.should eq("manual")
      view.subject.session.should be_nil
      view.target_host.should be_nil
    end
  end

  # The session accessors SequencerView shares with MinerView (#1463), and the manual paste's
  # two exceptions to them.
  describe "session accessors" do
    it "derives the chip, the filter's method and the origin from the request line" do
      view = Gori::Tui::SequencerView.new
      path = "/#{"a" * 40}"
      view.load("https://h.test", "PUT #{path} HTTP/1.1\r\nHost: h.test\r\n\r\n".to_slice, true, " sni.test ",
        Q::Config.new)
      view.request_line.should eq("PUT #{path} HTTP/1.1")
      view.request_method.should eq("PUT")
      view.summary.should eq("PUT /#{"a" * 11}…#{"a" * 15}")
      view.summary(200).should eq("PUT #{path}")
      view.label(10).should eq("PUT /…aaaa")
      view.name = "  login  "
      view.label(18).should eq("login")
      view.sni_override.should eq("sni.test")
      view.http2?.should be_true
      view.target.should eq("https://h.test")
      view.target_origin.should eq("https://h.test:443")
      view.dirty?.should be_true
      view.clear_dirty
      view.dirty?.should be_false

      blank = Gori::Tui::SequencerView.new
      blank.summary.should eq("request")
      blank.request_method.should eq("")
      blank.sni_override.should be_nil
    end

    it "names a manual paste by its token count, clipped like any summary" do
      view = Gori::Tui::SequencerView.new
      view.load("http://example.com", Bytes.empty, false, nil,
        Q::Config.new(mode: Q::Mode::Manual, manual_tokens: ["aa", "bb", "cc"]))
      view.summary.should eq("manual (3 tokens)")
      view.summary(8).should eq("manual …")
      view.label(18).should eq("manual (3 tokens)")
      view.target_origin.should eq("manual")
    end
  end
end

# The collection's tally line said nothing of a ^X once the toast was gone, and a stopped run
# with a request cap set read as `budget exhausted` — the guard its comment promised was missing.
describe "Gori::Tui::SequencerView after a stopped collection" do
  it "says stopped, and does not call a capped stop a budget hit" do
    cfg = Q::Config.new(mode: Q::Mode::LiveReplay, token_loc: Q::TokenLoc.cookie("SID"), goal: 500)
    cfg.max_requests = 5000_i64
    view = Gori::Tui::SequencerView.new
    view.load("http://t.test", "GET / HTTP/1.1\r\nHost: t.test\r\n\r\n".to_slice, false, nil, cfg)
    view.begin_run
    view.apply_progress(40, 40, 500, 0, 40_i64)
    view.finish_run(stopped: true)
    view.stopped?.should be_true
    view.budget_exhausted?.should be_false
    backend = MemoryBackend.new(120, 34)
    view.render(Gori::Tui::Screen.new(backend), Gori::Tui::Rect.new(0, 0, 120, 34), true)
    backend.contains?("40/500 collected").should be_true
    backend.contains?("err · stopped").should be_true
    backend.contains?("budget exhausted").should be_false

    view.begin_run
    view.stopped?.should be_false
  end

  # "raise max requests to finish" is no help to a run an error ended with requests to spare.
  it "does not call a run that ended in an error a budget hit" do
    cfg = Q::Config.new(mode: Q::Mode::LiveReplay, token_loc: Q::TokenLoc.cookie("SID"), goal: 500)
    cfg.max_requests = 1000_i64
    view = Gori::Tui::SequencerView.new
    view.load("http://t.test", "GET / HTTP/1.1\r\nHost: t.test\r\n\r\n".to_slice, false, nil, cfg)
    view.begin_run
    view.apply_progress(32, 32, 500, 0, 32_i64)
    view.finish_run(failed: true)
    view.finish_run # the DoneEvent behind it
    view.budget_exhausted?.should be_false
    view.begin_run
    view.finish_run
    view.budget_exhausted?.should be_true
  end
end

describe "Gori::Tui::SequencerView run cleanup" do
  it "resets the previous request count and releases cached pane content" do
    view = Gori::Tui::SequencerView.new
    view.append_sample(Q::Sample.new(index: 1, token: "example", status: 200,
      length: 7, duration_us: 0_i64, error: nil))
    view.open_detail
    view.detail_copy_all.should contain("example")
    view.close_detail
    view.@token.size.should eq(0)

    view.analysis_copy_all
    view.apply_progress(1, 1, 2, 0, 3_i64)
    view.begin_run
    view.focus.should eq(:samples)
    view.@requests.should eq(0_i64)
    view.@analysis.size.should eq(0)
    view.@token.size.should eq(0)
  end

  it "releases the engine when a run finishes" do
    view = Gori::Tui::SequencerView.new
    view.load("", Bytes.empty, false, nil,
      Q::Config.new(mode: Q::Mode::Manual, manual_tokens: ["example"]))
    with_store do |store|
      engine, err = view.build_engine(true, Gori::Scope.load(store), nil)
      err.should be_nil
      view.engine = engine
      view.begin_run
      view.finish_run
      view.engine.should be_nil
    end
  end
end
