require "../tab_controller"
require "../discover_view"
require "../../discover"
require "../../discover/adapters"
require "../../discover/plan"
require "../../outbound"
require "../../store"
require "../../plural"
require "./run_feed"

module Gori::Tui
  # The Discover sub-tab (under the Target parent tab). Spider + directory brute-force runs
  # are BACKGROUND jobs — starting one from a Sitemap/History space menu does NOT block;
  # progress shows on the bottom bar and completion posts a notification. Discovered
  # endpoints are persisted to the Store so they surface in the Sitemap. Modeled on
  # MinerController (start_run / drain_events / apply_event + the drain-before-rebind race
  # fix). Composed by TargetController, so it exposes frameless render_content /
  # handle_click_content seams instead of owning the tab frame.
  #
  # The body is two panes (RUNS list ↹ FINDINGS table): every launched run keeps a row, and
  # ^R/^X/p act on the SELECTED row, so a crawl started before the current one is still
  # reachable — see DiscoverView's note on what the single-card version cost.
  class DiscoverController < TabController
    DRAIN_CAP = 512

    def initialize(host : Host)
      super(host)
      @view = DiscoverView.new
      @view.set_registry(host.session.registry)
      @discover_events = Channel({DiscoverRun, Discover::Event}).new(256)
      @run_feed = RunFeed.new # how each crawl fiber hands its events over; see stop_all
      @persist_buf = [] of {Store::CapturedRequest, Store::CapturedResponse?}
      # Which findings row each buffered pair came from, same order as @persist_buf, so the
      # ids the batch returns can be handed back to the rows that will open them.
      @persist_owners = [] of {DiscoverRun, Int32}
    end

    def view : DiscoverView
      @view
    end

    def tab : Symbol
      :discover
    end

    def command_scope : Verb::Scope
      Verb::Scope::Discover
    end

    def body_badge : Symbol
      querying? ? :editor : :body
    end

    def shortcut_hints(menu : HintRow::Menu? = nil) : HintRow
      return HintRow.input("Keep", "Clear") if querying?
      row = HintRow.new(@host.session.registry, menu: menu)
      if @view.empty?
        row.note(DiscoverView::START_FROM, :primary)
      elsif @view.focus == :runs
        row.arrows("Runs")
        run_hints(row)
        row.add("Enter/Tab", "Findings", compact: "↵")
        row.verb("discover.dismiss", "Dismiss", :secondary)
      else
        if @view.selected_finding
          row.arrows("Move")
          row.verb("discover.open-flow", "Request+response")
          row.verb("discover.copy", "Copy", :secondary)
        end
        row.verb("discover.filter", "Filter")
        row.tab("Runs")
        run_hints(row)
      end
      row.menu_exit("Strip")
      row
    end

    private def run_hints(row : HintRow) : Nil
      if @view.current.try(&.running?)
        row.verb("discover.stop", "Stop")
        row.verb("discover.pause", "Pause")
      else
        row.verb("discover.run", "Run")
      end
    end

    # --- the FINDINGS `/` filter (a text sub-mode the shell claims ahead of the focus ring) ---
    def querying? : Bool
      @view.filter.editing?
    end

    def handle_query_key(ev : Termisu::Event::Key) : Bool
      @view.handle_filter_key(ev)
    end

    def set_preedit(text : String) : Bool
      @view.filter.set_preedit(text)
    end

    # `/` — narrow the FINDINGS table by status / source / URL. Refused with nothing to filter.
    def discover_filter : Nil
      return @host.status("no run selected — #{@view.start_hint}") unless @view.current
      @view.filter_start
    end

    # --- rendering (frameless seam for TargetController) ---
    def render_content(screen : Screen, rect : Rect, focus : Symbol) : Nil
      @view.render(screen, rect, focus == :body)
    end

    def render_body(screen : Screen, rect : Rect, focus : Symbol) : Nil
      BodyChrome.framed(screen, rect, focus == :body) { |inner| render_content(screen, inner, focus) }
    end

    def handle_click_content(content : Rect, mx : Int32, my : Int32) : Bool
      @host.focus_body
      # The RUNS card's run control, before the pane it rides. The badge tracks the SELECTED
      # run, so the click acts on the one it is describing — same as ^R/^X.
      if @view.run_chrome_hit(content, mx, my)
        @view.focus_pane(:runs)
        @view.current.try(&.running?) ? discover_stop : discover_run
        return true
      end
      @view.click(content, mx, my)
      true
    end

    def handle_click(rect : Rect, mx : Int32, my : Int32) : Bool
      handle_click_content(rect.inset(1, 1), mx, my)
    end

    # A pair on a FINDINGS row opens its flow — what ↵ / `o` (`discover.open-flow`) do, through
    # the same Host seam, because the hop into the History detail is the Runner's. A RUNS row
    # declines: ↵ there drills into the findings, which the pair's first press has done by
    # focusing the card, and there is no request of its own to open. Same `content` rect as
    # `handle_click_content`, so a pair hit-tests once.
    def handle_double_click_content(content : Rect, mx : Int32, my : Int32) : Bool
      return false unless idx = @view.findings_index_at(content, mx, my)
      @view.focus_pane(:findings)
      @view.select_finding(idx)
      @host.discover_open_flow
      true
    end

    def handle_double_click(rect : Rect, mx : Int32, my : Int32) : Bool
      handle_double_click_content(rect.inset(1, 1), mx, my)
    end

    # --- input ---
    # The FINDINGS `/` filter bar (a RowFilter, like Miner's and Authorize's).
    def body_takes_text? : Bool
      querying?
    end

    def handle_body_key(ev : Termisu::Event::Key) : Bool
      return handle_empty_key(ev) if @view.empty?
      if ev.key.space? && !ev.ctrl? && !ev.alt?
        @host.open_space_menu
        return true
      end
      return false if (ev.ctrl? || ev.alt?) && !ev.key.escape? # ^R/^X/^P fall through to the verb keymap
      return true if handle_pane_chord(ev)
      @view.focus == :runs ? handle_runs_key(ev) : handle_findings_key(ev)
    end

    private def handle_empty_key(ev : Termisu::Event::Key) : Bool
      key = ev.key
      return false unless key.escape? || nav_up?(ev) # `k` only BARE — see TabController#nav_up?
      @host.request_focus(:subtabs)                  # pop to Target's Sitemap|Discover strip (self-downgrades to :menu with no strip)
      true
    end

    # Keys that mean the same thing in either pane.
    private def handle_pane_chord(ev : Termisu::Event::Key) : Bool
      case
      when ev.key.escape? then @host.request_focus(:subtabs)
        # `[` / `]` used to cycle runs from either pane; they are the Global tab chords, and the
        # RUNS list's ↑/↓ (or `space → k/j`) is the way between runs now.
      else return false # `p` pause is a chord — the keymap's
      end
      true
    end

    # RUNS list: ↑/↓ walk the runs (which is what ^R/^X/p then act on), stepping off the
    # bottom into the findings table and off the top to the Sitemap|Discover strip.
    #
    # ↵ drills into the findings table — the master/detail step, and the reason the
    # `discover.open-flow` verb's `enter` chord never fires from this pane: a run row has no
    # request of its own to open, so ↵ here means "into the list that does".
    private def handle_runs_key(ev : Termisu::Event::Key) : Bool
      key = ev.key
      case
      when key.up?, key.lower_k?   then @view.runs_at_top? ? @host.request_focus(:subtabs) : @view.move_run(-1)
      when key.down?, key.lower_j? then @view.runs_at_bottom? ? @view.focus_pane(:findings) : @view.move_run(1)
      when key.enter?              then @view.focus_pane(:findings)
      else                              return false
      end
      true
    end

    private def handle_findings_key(ev : Termisu::Event::Key) : Bool
      key = ev.key
      case
      when key.up?, key.lower_k?   then @view.findings_at_top? ? @view.focus_pane(:runs) : @view.move(-1)
      when key.down?, key.lower_j? then @view.move(1)
      else                              return false
      end
      true
    end

    def body_scroll(delta : Int32) : Bool
      handle_wheel(delta)
    end

    def page_rows : Int32?
      @view.page_rows
    end

    # `y`: the selected finding's URL.
    def copy_row : Nil
      copy_text(@view.selected_finding.try(&.url) || "")
    end

    def handle_wheel(step : Int32) : Bool
      wheel_pane(@view.focus, step)
      true
    end

    # Pointer-aware: the card under the cursor scrolls, keyboard focus stays put. Same
    # content rect `handle_click_content` hit-tests with — under Target that is the rect
    # below the sub-tab strip, which the Target shell derives (`BodyChrome.content_rect`).
    def handle_wheel_at_content(step : Int32, mx : Int32, my : Int32, content : Rect) : Bool
      pane = @view.pane_at(content, mx, my)
      wheel_pane(pane || @view.focus, step)
      true
    end

    def handle_wheel_at(step : Int32, mx : Int32, my : Int32, rect : Rect) : Bool
      handle_wheel_at_content(step, mx, my, rect.inset(1, 1))
    end

    private def wheel_pane(pane : Symbol, step : Int32) : Nil
      pane == :runs ? @view.move_run(step) : @view.move(step)
    end

    # --- focus ring ---
    def pane_advance(dir : Int32) : Bool
      @view.empty? ? false : @view.pane_advance(dir)
    end

    def focus_first : Nil
      @view.focus_first
    end

    def focus_last : Nil
      @view.focus_last
    end

    # --- verbs (delegated by the Runner's ExecContext) ---
    def discover_run : Nil
      run = @view.current
      unless run
        @host.status("no run selected — #{@view.start_hint}")
        return
      end
      if run.running?
        @host.status("already running — #{shortcut_label("discover.stop")} to stop")
        return
      end
      drain_events # flush a just-finished run's trailing Done before start_run rebinds job_id
      if !run.findings.empty?
        @host.confirm("REPLACE RESULTS",
          "Re-run #{run.label(40)}?\nThe current #{Gori.plural(run.findings.size, "finding")} will be cleared.",
          confirm_label: "run", danger: false) do
          start_run(run) if @view.runs.any?(&.same?(run)) && !run.running?
        end
      else
        start_run(run)
      end
    end

    # Stops the SELECTED run, not "the" run — with several crawls in flight the operator has
    # to be told which row ^X landed on, and told when it landed on a finished one instead of
    # silently doing nothing while another run keeps sending.
    def discover_stop : Nil
      run = @view.current
      unless run && run.running?
        @host.status(@view.any_running? ? "selected run is not running — ↑/↓ to the running row, then #{shortcut_label("discover.stop")}" : "no run to stop")
        return
      end
      run.request_stop
      @host.status("stopping #{run.label(40)}…", :busy)
    end

    # Remove the selected run's row — the manual half of retention, since the list is append-
    # only for the session (a long dogfood run otherwise scrolls through dozens of finished
    # crawls). Refused while it is running or paused: the engine fiber outlives the row and
    # `drain_events` drops events for a run that left the list, so this would orphan a crawl
    # that is still sending. Findings already reached the Sitemap via the persist batch, so the
    # row is the only thing lost.
    def discover_dismiss : Nil
      run = @view.current
      unless run
        @host.status("no run selected")
        return
      end
      label = run.label(40)
      if run.running?
        @host.status("#{label} is still going — #{shortcut_label("discover.stop")} to stop it first")
        return
      end
      if !run.findings.empty?
        @host.confirm("DISMISS RUN",
          "Dismiss #{label}?\nIts #{Gori.plural(run.findings.size, "finding")} will be removed from this list.",
          confirm_label: "dismiss", danger: true) do
          next unless @view.runs.any?(&.same?(run))
          if @view.dismiss(run)
            @host.status(@view.empty? ? "dismissed #{label} — no runs left" : "dismissed #{label}")
          else
            @host.status("#{label} is still going — #{shortcut_label("discover.stop")} to stop it first")
          end
        end
        return
      end
      unless @view.dismiss(run)
        @host.status("#{label} is still going — #{shortcut_label("discover.stop")} to stop it first")
        return
      end
      @host.status(@view.empty? ? "dismissed #{label} — no runs left" : "dismissed #{label}")
    end

    # Halt EVERY live crawl (running OR paused) on a project-level exit — leave project /
    # quit close the whole Runner, and a crawl's engine fiber is referenced by nothing they
    # unwind, so without this it keeps its own sockets and runs the frontier to completion
    # against the target while the operator is back at the project picker with no bottom
    # bar, no run list and no key that could stop it.
    #
    # Same order and the same pair every tab-level close already uses: `request_stop` so
    # the engine unwinds, then `jobs.finish` NOW, because once the Runner exits
    # `drain_events` never runs again to see the Done event. A PAUSED run is included
    # deliberately — `running?` covers :paused, and a paused crawl still holds its
    # connections and would resume nothing but still never be reachable again.
    def stop_all : Nil
      @view.runs.each do |run|
        next unless run.running?
        run.request_stop
        @host.jobs.finish(run.job_id, :stopped, "project closed") if run.job_id != 0
      end
      # A stopped crawl still handles every in-flight outcome and releases its held findings,
      # and nothing drains @discover_events after this: detach, or its forwarder parks (RunFeed).
      @run_feed.detach
    end

    # The flow behind the findings cursor — what `o` opens. Answers for the CURSOR ROW whatever
    # pane has focus, because that row is drawn selected either way (the RUNS pane merely dims
    # it); `↵` from the RUNS list is the one that drills in first, and it never reaches here
    # (handle_runs_key consumes it). Returns nil having already said why there is nothing.
    #
    # The Runner does the opening: a captured flow's request/response belongs to History's
    # detail overlay, and reaching it is a CROSS-TAB hop this controller must not make (see
    # Runner#discover_open_flow, which is `sitemap_open_flow`'s hop from the same parent tab).
    def open_flow_target : Int64?
      if @view.empty?
        @host.status("no runs yet — #{@view.start_hint}")
        return nil
      end
      unless @view.selected_finding
        @host.status("no finding to open — this run found nothing")
        return nil
      end
      id = @view.selected_flow_id
      # A finding is persisted in the same drain tick that adds its row, so this is not a
      # "wait a moment" — it means the store write for this row did not land, and saying so
      # beats a detail overlay that silently opens some other flow.
      @host.status("no stored request/response for this finding — the project write did not land") unless id
      id
    end

    def discover_toggle_pause : Nil
      return unless run = @view.current
      if run.paused?
        run.resume
        @host.jobs.pause(run.job_id, false)
        @host.status("resumed #{run.label(40)}")
      elsif run.running?
        run.pause
        @host.jobs.pause(run.job_id, true)
        @host.status("paused #{run.label(40)} — p to resume")
      else
        @host.status("selected run is #{run.status} — nothing to pause")
      end
    end

    # --- cross-surface entry: launch a run from a seed (called by the Runner after the
    #     config overlay confirms). Runs in the background; the caller may switch here. ---
    # nil when the run started, else why it could not. A refused run is not listed: the
    # popup stays up with the target to fix, rather than leaving a dead row behind.
    def start_session(target : String, config : Discover::Config) : String?
      run = DiscoverRun.new(target, config)
      engine, err = build_engine(run)
      return err || "can't start discovery" unless engine
      @view.add(run)
      launch_run(run, engine)
      nil
    end

    def reveal_session(id : Int64, activate : Proc(Nil)) : Bool
      return false unless @view.select_run_by_id(id)
      activate.call
      true
    end

    # --- run lifecycle ---
    private def start_run(run : DiscoverRun) : Nil
      engine, err = build_engine(run)
      unless engine
        @host.status(err || "can't start discovery")
        return
      end
      launch_run(run, engine)
    end

    private def launch_run(run : DiscoverRun, engine : Discover::Engine) : Nil
      # A key handled in the same tick as the exit, after stop_all: the feed is detached, so
      # nothing would ever read this run's events (RunFeed).
      return @host.status("project is closing") if @run_feed.detached?
      run.engine = engine
      run.begin_run
      run.job_id = @host.jobs.start(:discover, run.label(40), goto: Jobs::Goto.new(:target, run.id))
      events = @discover_events
      feed = @run_feed # see FuzzerController#start_run: keep consuming after a dropped delivery
      terminal_sent = false
      spawn(name: "gori-discover") do
        engine.run do |ev|
          case ev
          when Discover::ProgressEvent
            feed.offer(events, {run, ev})
          else
            # Done/Error is the run's VERDICT. Once one is on the channel the rescue below
            # must not send a second: `apply_event`'s ErrorEvent arm re-finishes the row,
            # so a raise on the way out of a COMPLETED run would relabel it :error and fire
            # an error notification for work that succeeded. (`jobs.finish` keeps the first
            # terminal state, so the job itself was already safe — nothing else was.)
            terminal_sent = true if ev.is_a?(Discover::DoneEvent) || ev.is_a?(Discover::ErrorEvent)
            feed.deliver(events, {run, ev}) # Finding/Baseline/Done/Error — blocking, never dropped
          end
          engine.stop if feed.detached? # nothing reads it any more
        end
      rescue ex
        # An unrescued raise in a `spawn` block kills only this fiber and prints to STDERR,
        # which under the TUI is the alternate screen (#411) — so a bug in the crawl garbled
        # the display AND left no terminal event behind. Without one the row stays `:running`
        # for the rest of the session: its bottom-bar job never finishes (the spinner turns
        # forever and the exit prompt keeps counting it), and `discover_dismiss` refuses the
        # row because it still reads as live. The engine already reports its own setup /
        # frontier failures this way, so reuse that channel rather than inventing a second way
        # to say the same thing — `apply_event`'s ErrorEvent arm does the whole finish.
        ::Log.error(exception: ex) { "discover run fiber died" }
        # `ex.class` too — see the Miner's sibling. No `ensure` here because the row's status
        # lives on the main fiber: this event IS the finish, so there is nothing local to clear.
        feed.deliver(events, {run, Discover::ErrorEvent.new("#{ex.class}: #{ex.message}")}) unless terminal_sent
      end
      @host.status("discovering #{run.target} in the background#{scope_note(run)} — watch the bottom bar / notifications")
    end

    # View state → Discover::PlanOptions → the ONE builder every surface shares. The run's
    # `config` is passed by REFERENCE on purpose: the discover config overlay edits that same
    # instance while the row is selected, so a ^R re-run must read it, not a snapshot.
    #
    # `Outbound.interactive` is the TUI's Layer-1 policy (no up-front gate — the operator
    # chose this target from the Sitemap/History; Sandbox and EXCLUDE still bound the crawl
    # through the ScopePolicy the builder derives from it). The session's LIVE HostOverrides
    # instance is handed over rather than a fresh `HostOverrides.load`, so an override the
    # operator adds in the Project tab mid-session applies to the next run (issue #367) — the
    # Fuzzer/Miner/Sequencer/Repeater tabs used to drop this argument entirely and silently
    # dial the real DNS answer while `gori run discover` pinned it.
    private def build_engine(run : DiscoverRun) : {Discover::Engine?, String?}
      session = @host.session
      # The realistic half of the header check, and the one the overlay cannot make: the
      # line the operator typed is fine and the ENV VAR is not (`Authorization: Bearer
      # $TOKEN` where TOKEN was read from a file and kept its trailing newline). It has to
      # run HERE — after the project's env is hydrated, before any traffic — because
      # `Headers.expand`'s send-time backstop drops the header on every probe without a
      # word, and by then the crawl is already running. `Headers.unsafe_expanded` had
      # exactly one caller in the tree (`gori run discover`); this is the second.
      if unsafe = Discover::Headers.unsafe_expanded(run.config.headers).first?
        return {nil, "header #{unsafe.inspect} rejected — its value contains CR or LF after " \
                     "env expansion, which would splice extra headers into every probe"}
      end
      options = Discover::PlanOptions.new(run.target, config: run.config,
        verify: !session.config.insecure_upstream?, overrides: session.host_overrides)
      plan = Discover::Plan.build(options, Gori::Outbound.interactive(session.scope))
      run.outside_scope = plan.seed_outside_scope?
      {plan.engine, nil}
    rescue ex : Discover::PlanError
      {nil, discover_plan_error(ex)}
    rescue ex
      {nil, "config error: #{ex.message}"}
    end

    # The Discover tab's wording for a plan the run can't produce. The builder reports the
    # machine-readable `reason`; naming the tab's own hotkeys and panes is ours.
    private def discover_plan_error(ex : Discover::PlanError) : String
      # The HTTP/3 refusal (#825) reuses BadTarget, whose sentence would send the operator to
      # the URL syntax; it is asked first.
      if why = ex.http3_refusal
        return Fmt.h3_refusal(why)
      end
      case ex.reason
      in Discover::PlanError::Reason::NoTarget
        "no target — #{@view.start_hint}"
      in Discover::PlanError::Reason::BadTarget
        "invalid target — use scheme://host[:port][/path]"
      in Discover::PlanError::Reason::NoTechnique
        "enable spider or brute-force in the run config first"
      in Discover::PlanError::Reason::Wordlist
        "wordlist error: #{ex.detail}"
      in Discover::PlanError::Reason::UnresolvedEnv
        Tui.unresolved_env_status(ex.detail)
      end
    end

    # --- async drain (run-loop tick) ---
    def drain_events : Bool
      applied = false
      n = 0
      while n < DRAIN_CAP && (pair = poll(@discover_events))
        n += 1
        run, ev = pair
        next unless @view.runs.any?(&.same?(run)) # run gone → drop
        apply_event(run, ev)
        applied = true
      end
      flush_persist if applied
      applied
    end

    private def apply_event(run : DiscoverRun, ev : Discover::Event) : Nil
      case ev
      when Discover::FindingEvent
        idx = run.add_finding(ev.finding)
        run.found = run.findings.size
        queue_persist(run, idx, ev.finding, ev.exchange)
      when Discover::ProgressEvent
        p = ev.progress
        run.sent = p.sent
        run.found = p.found
        run.errors = p.errors
        run.queued = p.queued
        @host.jobs.progress(run.job_id, p.found, nil, "#{p.found} found · #{p.sent} sent")
      when Discover::BaselineEvent
        # per-directory soft-404 calibration — no UI row (surfaced via stats)
      when Discover::DoneEvent
        run.sent = ev.progress.sent
        run.found = ev.progress.found
        run.errors = ev.progress.errors
        run.queued = ev.progress.queued
        run.stats = ev.stats
        # A sweep that stopped on its BUDGET is not the same sweep as one that finished, and
        # `:done` over an unfinished crawl reads as "that is the whole surface". The engine
        # already says which (`Discover::DoneEvent#budget_exhausted` — discover has no stable
        # denominator a consumer could derive it from); this was the one consumer ignoring it.
        run.status = if ev.stopped
                       :stopped
                     elsif ev.budget_exhausted
                       :budget_exhausted
                     else
                       :done
                     end
        finish_job(run, ev)
        # A finished row stays for the session; its engine (frontier, seen sets, clusters) is
        # only needed to stop/pause a live crawl, so let it go.
        run.engine = nil
      when Discover::ErrorEvent
        run.engine = nil
        run.status = :error
        run.error_msg = ev.message
        @host.jobs.finish(run.job_id, :error, ev.message)
        msg = "Discover: #{ev.message} on #{run.target}"
        log_event(run, :error, msg)
        push_notification(run, :error, msg)
        @host.status("discover error: #{ev.message}", :error)
      end
    end

    private def finish_job(run : DiscoverRun, ev : Discover::DoneEvent) : Nil
      n = run.findings.size
      @host.jobs.finish(run.job_id, :done, "#{n} found")
      tail = if ev.stopped
               " (stopped)"
             elsif ev.budget_exhausted
               " — budget exhausted, #{ev.progress.queued} queued unexplored (raise max requests to finish)"
             elsif (refused = ev.stats.scope_refused) > 0
               " — #{Gori.plural(refused, "candidate")} refused by scope mid-run, a partial sweep"
             elsif note = ev.stats.seed_note
               " — #{note}"
             else
               scope_note(run)
             end
      msg = "Discover: #{Gori.plural(n, "endpoint")} on #{run.target}#{tail}"
      level = n > 0 ? :success : :info
      log_event(run, level, msg)
      push_notification(run, level, msg)
      @host.status(msg) if Settings.notify_toast?
    end

    # The include boundary binds whether or not the scope lens is on (`Discover::Plan`), so a
    # seed outside it ends the crawl at the seed: say so instead of a bare "done".
    private def scope_note(run : DiscoverRun) : String
      run.outside_scope? ? " — the seed is outside the scope rules, so links outside them are not followed" : ""
    end

    private def push_notification(run : DiscoverRun, level : Symbol, msg : String) : Nil
      @host.notifications.push(level, msg, Jobs::Goto.new(:target, run.id), source: "discover")
    end

    private def log_event(run : DiscoverRun, level : Symbol, msg : String) : Nil
      @host.session.store.insert_event("discover", "job_done", level, msg,
        goto_tab: "target", goto_session_id: run.id)
    end

    # --- persistence: discovered endpoints → Store → Sitemap / History ---
    #
    # The run itself keeps no bytes: the exchange goes straight into the batch and is dropped,
    # and the row keeps only the flow id it became (`discover_open_flow` opens it from the
    # store). That is what lets a long crawl retain nothing per finding but its row.
    private def queue_persist(run : DiscoverRun, idx : Int32, f : Discover::Finding,
                              exchange : Discover::Exchange?) : Nil
      pair = Discover::Persist.flow_pair(f, run.persist_base + idx + 1, exchange,
        surface: Gori::FlowSource::Surface::Tui)
      @persist_buf << {pair.request, pair.response}
      @persist_owners << {run, idx}
    end

    private def flush_persist : Nil
      return if @persist_buf.empty?
      ids = @host.session.store.insert_import_batch_ids(@persist_buf)
      # Pair by POSITION, and only when the writer answered for the whole batch — a rolled-back
      # batch replies with an empty array, and a short reply would slide every id onto the wrong
      # row. No id simply means the row cannot be opened yet, which the verb reports.
      if ids.size == @persist_owners.size
        @persist_owners.each_with_index { |(run, idx), i| run.set_flow_id(idx, ids[i]) }
      end
      clear_persist
    rescue ex
      # A store write failure must not wedge the drain — but the operator has no other signal
      # that these captures were lost, and the rows keep no bytes, so they can never be opened
      # later. Say so, on the toast AND in the notification centre (the toast is one keypress
      # from gone).
      lost = @persist_buf.size
      clear_persist
      @host.status("discover: #{lost} captured exchange#{lost == 1 ? "" : "s"} not saved (store busy: #{ex.message}) — their rows can't be opened", :error)
    end

    private def clear_persist : Nil
      @persist_buf.clear
      @persist_owners.clear
    end
  end
end
