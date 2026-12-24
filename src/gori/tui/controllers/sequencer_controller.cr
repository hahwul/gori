require "../tab_controller"
require "../sequencer_view"
require "../sequence_config_overlay"
require "./seeded_tool_tabs"
require "../../store"
require "../../sequencer"
require "../../env"
require "../../proxy/codec/http1"
require "../../plural"

module Gori::Tui
  # One open sequencing session (a sub-tab under the Sequencer tab). `flow_id` is the
  # source History flow (nil for a manual or Repeater-seeded one); `db_id` is the
  # persisted `sequencer_sessions` row id.
  record SequencerTab, view : SequencerView, flow_id : Int64?, db_id : Int64?

  # The Sequencer tab: independent token-randomness sessions (sub-tabs). A collection is
  # a BACKGROUND job — seeding one from History's space menu does NOT switch here; a
  # manual paste ("Send selection to Sequencer") does. Session config persists across
  # reopen; collected tokens are live secrets and stay in-memory (never on disk).
  class SequencerController < TabController
    include SeededToolTabs

    def initialize(host : Host)
      super(host)
      @sessions = [] of SequencerTab
      session_rows.each { |rec| @sessions << restore_tab(rec) }
      @current_idx = @sessions.empty? ? -1 : 0
      @seq_events = Channel({SequencerView, Sequencer::Event}).new(256)
    end

    # Tokens collected across the sub-tabs. They are never written to the project.
    def unsaved_tokens : Int32
      @sessions.sum(&.view.sample_count)
    end

    def tab : Symbol
      :sequencer
    end

    def command_scope : Verb::Scope
      Verb::Scope::Sequencer
    end

    # --- shell-facing accessors ---
    def count : Int32
      @sessions.size
    end

    def current_view : SequencerView?
      current_tab_obj.try(&.view)
    end

    def view_at(idx : Int32) : SequencerView?
      (0 <= idx < @sessions.size) ? @sessions[idx].view : nil
    end

    def shortcut_hints(menu : HintRow::Menu? = nil) : HintRow
      row = HintRow.new(@host.session.registry, menu: menu)
      unless v = current_view
        row.note("No session", :primary)
        row.escape("Tabs")
        return row
      end
      case v.focus
      when :detail
        row.arrows("Scroll")
        row.escape("Back")
        return row
      when :analysis
        row.arrows("Scroll")
        row.direction("left", "Samples")
      when :samples
        row.arrows("Select") if v.selected_sample
        row.direction("right", "Analysis")
        row.enter("Detail") if v.selected_sample
      end
      if v.running?
        row.verb("sequence.stop", "Stop")
      else
        row.verb("sequence.run", "Run")
      end
      row.verb("sequence.configure", "Config", :secondary)
      row.tab("Pane", :secondary)
      row.menu_exit("Strip")
      row
    end

    private def navigable_pane?(pane : Symbol) : Bool
      pane == :config || pane == :samples || pane == :analysis
    end

    # A bare key past SeededToolTabs#handle_body_key (a ctrl/alt chord never gets here).
    #
    # A printable no pane here uses (only `j`/`k` are) goes on to the keymap: ⇧E is
    # sequence.export, bare `c` sequence.configure, `?` help.hotkeys, and anything unbound
    # reads `‹z› — nothing bound here` as on every other tab. This used to swallow them all,
    # so a key the keymap owns had to be declined BY NAME or it never fired (a rebind of
    # `sequence.configure` moved nothing; `?` opened nothing from this body).
    #
    # Two stay here: Global's `i` holds all traffic and `c` stops capture, which a stray press
    # in DETAIL (where `c` is not configure) must not do. They are named the same way.
    private def session_key(ev : Termisu::Event::Key, v : SequencerView, c : Char?) : Bool
      # PgUp/PgDn/Home/End over SAMPLES go to the Runner's page/jump route (`body_scroll`
      # below), declined by name for the same reason. ANALYSIS and DETAIL keep them: there
      # they are the read pane's line-edge and page motions, ⇧ extending (#1419).
      return false if v.focus == :samples && page_nav_key?(ev.key)
      if c && !c.control? && !{' ', 'j', 'k'}.includes?(c)
        return false unless c == 'i' || (c == 'c' && v.focus == :detail)
        name_unbound(c)
        return true
      end
      ev.key.escape? ? handle_escape(v) : handle_pane_key(ev, v)
      true
    end

    private def name_unbound(c : Char) : Nil
      return unless hint = Runner.unbound_key_hint(Verb::Chord.new(c.to_s), @host.session.registry)
      @host.status(hint.plain)
    end

    private def handle_pane_key(ev : Termisu::Event::Key, v : SequencerView) : Nil
      case v.focus
      when :config   then handle_config(ev, v)
      when :samples  then handle_samples(ev, v)
      when :analysis then handle_analysis(ev, v)
      when :detail   then handle_detail(ev, v)
      end
    end

    private def handle_config(ev : Termisu::Event::Key, v : SequencerView) : Nil
      key = ev.key
      if key.down? || key.lower_j?
        v.focus_pane(:samples)
      elsif key.up? || key.lower_k?
        @host.request_focus(subtab_strip_shown? ? :subtabs : :menu)
      end
    end

    private def handle_samples(ev : Termisu::Event::Key, v : SequencerView) : Nil
      key = ev.key
      case
      when key.enter? then v.open_detail
      when key.right?
        v.focus_pane(:analysis) # side-by-side: cross to Analysis; stacked: still the next pane
      when key.down?, key.lower_j?
        # Stacked layout: ↓ past the last sample drops into Analysis below.
        if !v.side_by_side? && v.samples_at_bottom?
          v.focus_pane(:analysis)
        else
          v.samples_move(1)
        end
      when key.up?, key.lower_k? then v.samples_at_top? ? v.focus_pane(:config) : v.samples_move(-1)
      end
    end

    private def handle_analysis(ev : Termisu::Event::Key, v : SequencerView) : Nil
      key = ev.key
      case
      when key.left?
        v.focus_pane(:samples)
      when key.up?, key.lower_k?
        if v.analysis_at_top?
          # Side-by-side: up leaves to Config; stacked: Analysis sits under Samples.
          v.focus_pane(v.side_by_side? ? :config : :samples)
        else
          v.analysis_move(-1, ev.shift?)
        end
      when key.down?, key.lower_j?
        v.analysis_move(1, ev.shift?)
      else
        v.analysis_motion_key(ev) # Home / End / PgUp / PgDn, ⇧ extending
      end
    end

    private def handle_detail(ev : Termisu::Event::Key, v : SequencerView) : Nil
      key = ev.key
      if key.up? || key.lower_k?
        v.detail_move(-1, ev.shift?)
      elsif key.down? || key.lower_j?
        v.detail_move(1, ev.shift?)
      else
        v.detail_motion_key(ev) # Home / End / PgUp / PgDn, ⇧ extending
      end
    end

    def handle_click(rect : Rect, mx : Int32, my : Int32) : Bool
      body = body_rect_below_filter(rect)
      return true unless v = current_view
      # The SEQUENCER card's run control, before the pane it rides.
      if v.config_chrome_hit(body, mx, my)
        @host.focus_body
        v.focus_pane(:config)
        v.running? ? sequence_stop : sequence_run
        return true
      end
      # The SAMPLES gauge on the card hairline, which `pane_at`'s rects exclude.
      if row = v.samples_gauge_row(body, mx, my)
        @host.focus_body
        v.focus_pane(:samples)
        v.select_sample_row(row)
        return true
      end
      if pane = v.pane_at(body, mx, my)
        @host.focus_body
        # SAMPLES defers its own `focus_pane` into `click_samples`: that test reads `v.focus`,
        # so focusing first would make "already focused" always true and a first click on the
        # selected row of an unfocused pane would open the detail outright.
        if pane == :samples
          click_samples(v, body, mx, my)
        else
          v.focus_pane(pane) unless pane == :detail
          # The ANALYSIS report takes a row cursor from the pointer; CONFIG is a field list
          # the click already selected in.
          v.analysis_click(v.analysis_body(body), mx, my) if pane == :analysis
          v.detail_click(body, mx, my) if pane == :detail
        end
      end
      true
    end

    # A double-click on a SAMPLES row runs ↵ on it (#969's contract): select, then open the
    # detail. False off the list — the ANALYSIS rows are two columns with no word to select,
    # so there the plain click stands.
    def handle_double_click(rect : Rect, mx : Int32, my : Int32) : Bool
      body = body_rect_below_filter(rect)
      return false unless v = current_view
      return false unless v.pane_at(body, mx, my) == :samples
      return false unless row = v.samples_row_at(body, mx, my)
      @host.focus_body
      v.focus_pane(:samples)
      v.select_sample_row(row)
      v.open_detail
      true
    end

    # Select the row under the cursor, or — a second click on the already-selected row while
    # SAMPLES already holds focus — open its detail, so the mouse matches ↵. The same
    # select-then-open every other list in the tree uses; this one took no row click at all.
    private def click_samples(v : SequencerView, body : Rect, mx : Int32, my : Int32) : Nil
      already = v.focus == :samples
      row = v.samples_row_at(body, mx, my)
      if row && already && row == v.samples_selected_index
        v.open_detail
      else
        v.focus_pane(:samples)
        v.select_sample_row(row) if row
      end
    end

    # --- mouse drag + double-click (see TabController#supports_drag?) ---
    # The ANALYSIS report only: a drag grows the row selection. No word to double-click — its rows
    # are two columns, so the double-click declines and the plain click stands.
    def supports_drag? : Bool
      current_view.try { |v| v.focus == :analysis || v.focus == :detail } || false
    end

    def handle_drag(rect : Rect, mx : Int32, my : Int32) : Nil
      return unless v = current_view
      body = body_rect_below_filter(rect)
      case v.focus
      when :analysis then v.analysis_click(v.analysis_body(body), mx, my, selecting: true)
      when :detail   then v.detail_click(body, mx, my, selecting: true)
      end
    end

    # --- READ-pane delegators (the ANALYSIS read verbs + the Runner's read_* ladders) ---
    # Two read panes, one set of delegators, chosen by focus: the ANALYSIS report and the TOKEN
    # field list. Both are `line_select_only` row cursors over `"label  value"` projections, so a
    # verb needs to know only which pane the operator is in.
    def sequencer_analysis_readable? : Bool
      current_view.try { |v| v.focus == :analysis || v.focus == :detail } || false
    end

    def sequencer_samples_readable? : Bool
      current_view.try { |v| v.focus == :samples && !v.selected_sample.nil? } || false
    end

    def selection_active? : Bool
      v = current_view
      return false unless v
      v.focus == :detail ? v.detail_selection? : v.analysis_selection?
    end

    def selection_text : String
      v = current_view
      return "" unless v
      v.focus == :detail ? v.detail_copy_text : v.analysis_copy_text
    end

    def select_line : Nil
      v = current_view || return
      v.focus == :detail ? v.detail_select_line : v.analysis_select_line
    end

    def clear_selection : Nil
      v = current_view || return
      v.focus == :detail ? v.detail_clear_selection : v.analysis_clear_selection
    end

    # The SAMPLES list's `y`: the token under the cursor, which is what an operator quotes.
    private def copy_sample(v : SequencerView) : Nil
      sample = v.selected_sample || return
      copy_text(sample.token || "", "sample ##{sample.index}")
    end

    # `y`: the selected report rows, or the whole entropy report when nothing is selected. The
    # report is the finding — a randomness verdict you cannot paste into an issue is half a tool.
    def sequencer_copy : Nil
      v = current_view
      return copy_sample(v) if v && v.focus == :samples
      return unless v && (v.focus == :analysis || v.focus == :detail)
      detail = v.focus == :detail
      sel = detail ? v.detail_selection? : v.analysis_selection?
      text = if sel
               detail ? v.detail_copy_text : v.analysis_copy_text
             else
               detail ? v.detail_copy_all : v.analysis_copy_all
             end
      return if text.empty?
      copy_text(text, sel ? nil : "all")
    end

    # --- report out: export to a file, or file the verdict as an Issue ---

    # Whether there is a verdict to report at all — the availability gate both verbs share, so
    # neither shows up on a session that has collected nothing.
    def sequencer_report_ready? : Bool
      current_view.try { |v| v.report.usable_count > 0 } || false
    end

    # Write this session's randomness report to `path` (the destination came from
    # ExportOverlay). Returns whether the shell should CLOSE the popup: a correctable failure
    # returns false so the card stays up with the typed path intact, the same rule
    # `issues_export_to` follows.
    #
    # The trailing newline matches the Issues/Notes exports and `gori run sequence`, so the
    # same verdict written from the TUI and from the CLI produces byte-identical files.
    def sequencer_export_to(format : Symbol, destination : ProjectArchive::ExportDestination, rep : Sequencer::Stats::Report,
                            subject : Sequencer::Present::Subject) : Bool
      path = destination.path
      content = if format == :json
                  Sequencer::Present.report_json(rep)
                else
                  Sequencer::Present.report_markdown(rep, subject, heading: "Token randomness")
                end
      ProjectArchive.write_export_file(destination, content.ends_with?('\n') ? content : "#{content}\n", @host.session.project)
      msg = "exported #{rep.rating.label} report · #{rep.usable_count} tokens → #{path}"
      # Only warn when the report landed INSIDE the ephemeral project dir — a file written to
      # the operator's cwd outlives the project just fine (same rule as issues_export_to).
      msg += "  ⚠ temp project — copy it before closing" if @host.session.project.ephemeral? && path.starts_with?(@host.session.project.dir)
      @host.status(msg)
      true
    rescue ex
      @host.status("export failed: #{ex.message}", :error)
      false
    end

    # File the current verdict in the Issues report — the Sequencer's counterpart to
    # `Probe::Triage.promote`. Until this existed a CRITICAL grade lived and died inside the
    # session: collected tokens are never persisted, so closing the tab took the finding with
    # it. The Issue carries the Markdown report as its notes and the seeding flow as evidence,
    # and no token value (see `Present.report_markdown`).
    def sequencer_promote : Nil
      tab = current_tab_obj
      v = tab.try(&.view)
      return @host.status("no sequencer session") unless tab && v
      rep = v.report
      return @host.status("nothing to file — collect tokens first (#{shortcut_label("sequence.run")})") if rep.usable_count == 0
      return @host.status("nothing to file — #{rep.rationale}") if rep.rating.inconclusive?
      store = @host.session.store
      severity = Store::Severity.parse?(Sequencer::Present.issue_severity_label(rep)) || Store::Severity::Info
      id = store.insert_issue(Sequencer::Present.issue_title(rep, v.subject), severity, v.target_host, tab.flow_id)
      # insert_issue returns 0 — NOT nil — when the write never committed (busy/locked/closing
      # store), and 0 is TRUTHY in Crystal. Reporting success there would tell the operator a
      # finding is recorded when nothing was written; the same trap Probe::Triage.promote names.
      return @host.status("could not file the issue (store busy) — nothing was written, try again", :error) if id == 0
      # A failed notes update leaves the Issue standing with its title and severity, which is
      # still the finding — say which half landed rather than claim the whole thing did.
      if store.update_issue(id, notes: Sequencer::Present.report_markdown(rep, v.subject))
        @host.status("filed issue ##{id} (#{severity.label}) — see the Issues tab")
      else
        @host.status("filed issue ##{id} (#{severity.label}), but the report body did not save — store busy")
      end
    end

    # PgUp/PgDn/Home/End over SAMPLES. `samples_move` clamps the Runner's ±JUMP_ROWS and
    # re-asks the tail-follow, so End during a collection re-arms it and Home disarms it.
    # Any other pane is not this route's: CONFIG has no list, ANALYSIS/DETAIL take the keys
    # in `handle_body_key`.
    def body_scroll(delta : Int32) : Bool
      v = current_view
      return false unless v && v.focus == :samples
      v.samples_move(delta)
      true
    end

    def page_rows : Int32?
      v = current_view
      v.samples_page_rows if v && v.focus == :samples
    end

    private def wheel_pane(v : SequencerView, pane : Symbol, step : Int32) : Nil
      case pane
      when :samples  then v.samples_move(step)
      when :analysis then v.analysis_wheel(step) # viewport only — ↑/↓ are the cursor
      when :detail   then v.detail_wheel(step)   # viewport only — ↑/↓ are the cursor
      end
    end

    # --- cross-tab seeds ---
    def build_seed_from_flow(id : Int64) : SequenceSeed?
      return nil unless detail = @host.session.store.get_flow(id)
      built = Repeater::FlowRequest.build(detail)
      loc = nil.as(Sequencer::TokenLoc?)
      cookies = [] of String
      headers = [] of String
      if raw = flow_response(detail)
        loc = Sequencer::Extract.autodetect(raw)
        cookies = Sequencer::Extract.candidate_cookies(raw)
        headers = Sequencer::Extract.candidate_headers(raw)
      end
      SequenceSeed.new(built.target, built.bytes, built.http2, built.sni, id,
        SeededSession.request_summary(built.bytes), Sequencer::Mode::LiveReplay, loc, cookies, headers,
        http3: built.http3)
    end

    # NO `Env.expand` here: `Sequencer::Plan.build` expands the request once, at run time.
    # Expanding at seed time as well would resolve a var whose value itself contains a
    # `$TOKEN` twice, and would freeze the resolved value into the persisted session — a
    # sequenced request keeps its `$TOKEN`s like the Repeater editor does. CRLF promotion is
    # byte-wise for the reason given over `MinerController#build_seed_from_request`.
    def build_seed_from_request(target : String, request_text : String, http2 : Bool, sni : String?,
                                http3 : Bool = false) : SequenceSeed
      bytes = Env.normalize_crlf(request_text.to_slice)
      SequenceSeed.new(target, bytes, http2, sni, nil, SeededSession.request_summary(bytes),
        Sequencer::Mode::LiveReplay, nil, [] of String, [] of String, http3: http3)
    end

    # A seed describing the CURRENT session, for reconfiguring its descriptor in place.
    #
    # `config:` is what makes this a RECONFIGURE rather than a fresh card wearing the old
    # descriptor: `SequenceConfigOverlay#build_config` returns a whole `Config`, so every
    # cycler the card opens on is applied on Start — and opening them all on their defaults
    # reset a session's samples / max requests / concurrency / notify behind the operator.
    def build_seed_from_current : SequenceSeed?
      return nil unless v = current_view
      return nil if v.config.mode.manual? # manual sessions have no descriptor to configure
      SequenceSeed.new(v.target, v.request_bytes, v.http2?, v.sni_override, nil,
        v.summary, v.config.mode, v.config.token_loc, [] of String, [] of String,
        config: v.config, http3: v.http3?)
    end

    private def flow_response(detail : Store::FlowDetail) : Repeater::Result?
      head = detail.response_head
      return nil unless head
      resp = Proxy::Codec::Http1.parse_response_head(head) rescue nil
      Repeater::Result.new(head, detail.response_body, resp, 0_i64)
    end

    # --- send-selection: selected text becomes manual sample(s) ---
    def sequence_from_text(payload : String) : Nil
      # `split('\n')` (a Char, byte-safe) and not `split(/\r?\n/)`: the payload is a band the
      # operator selected in a pane whose lines can be raw captured bytes, and PCRE2 raises on
      # a non-UTF-8 subject. The `.strip` already drops the CR the regex used to consume.
      tokens = payload.split('\n').map(&.strip).reject(&.empty?)
      return @host.status("nothing to analyze") if tokens.empty?
      # Append into the current manual session only when it is NOT still collecting — starting
      # a run under a live fiber would spawn a second concurrent engine feeding the same view
      # (corrupted stats + orphaned job). A running session instead gets a fresh session below.
      if (v = current_view) && v.config.mode.manual? && !v.running? && @host.active_tab == :sequencer
        v.append_manual_tokens(tokens)
        save_current
        drain_events
        start_run(v)
        @host.status("added #{Gori.plural(tokens.size, "token")} — analyzing")
      else
        config = Sequencer::Config.new(mode: Sequencer::Mode::Manual, manual_tokens: tokens)
        view = SequencerView.new
        view.load("", Bytes.empty, false, nil, config)
        open_session(view, nil)
        @host.goto_tab(:sequencer)
        start_run(view)
        @host.status("sequencer ← #{tokens.size} manual token#{tokens.size == 1 ? "" : "s"}")
      end
    end

    # --- start / reconfigure sessions (called by the Runner after the overlay confirms) ---
    def start_session(seed : SequenceSeed, config : Sequencer::Config) : Nil
      view = SequencerView.new
      # `flow_id != nil` IS the provenance test: `build_seed_from_flow` is the only
      # constructor that sets it, and its bytes come straight from `FlowRequest.build`.
      # Same one-line test `gori run sequence` makes on `--flow`.
      view.load(seed.target, seed.request, seed.http2, seed.sni, config,
        evidence: !seed.flow_id.nil?, http3: seed.http3)
      open_session(view, seed.flow_id) # NB: NO goto_tab — the collection runs in the background
      start_run(view)
    end

    # Why a reconfigure cannot proceed, or nil when it can. Asked at the OPEN as well as at
    # Start, so the operator is not invited to fill in a whole card — which now arrives
    # carrying the session's own knobs — only to be refused by the commit.
    def reconfigure_blocked_reason(v : SequencerView? = current_view) : String?
      return nil unless v && v.running?
      "stop the collection first (#{shortcut_label("sequence.stop")}) to reconfigure"
    end

    # `v` is the session the card was opened on, not whichever is current at Start: the
    # per-tick reconcile runs under the card, and a peer's close moves the selection.
    def reconfigure_current(config : Sequencer::Config, v : SequencerView) : Nil
      unless idx = @sessions.index(&.view.same?(v))
        return @host.status("that session was closed — nothing reconfigured")
      end
      @current_idx = idx
      # Restarting under a live collection would spawn a second engine fiber feeding the same
      # view (interleaved samples → corrupted randomness stats, orphaned job). The open-time
      # check above is the courtesy; this one is what actually guards the engine.
      if why = reconfigure_blocked_reason(v)
        @host.status(why)
        return
      end
      v.set_config(config)
      save_current
      drain_events
      start_run(v)
    end

    private def open_session(view : SequencerView, flow_id : Int64?) : Nil
      @sessions << SequencerTab.new(view, flow_id, persist_new(view, flow_id))
      @current_idx = @sessions.size - 1
      reveal_active_subtab
    end

    private def persist_new(view : SequencerView, flow_id : Int64?) : Int64?
      # Manual sessions hold only pasted tokens (secrets) and an empty request — kept
      # purely in-memory (db_id nil), like ephemeral WS/gRPC repeaters. This also avoids a
      # NOT NULL constraint on the empty `request` blob, and honours "tokens never persist".
      return nil unless stored_session?(view)
      id = @host.session.store.insert_sequencer_session(view.target_origin, view.request_bytes, view.http2?,
        view.sni_override, view.config_json, flow_id || view.captured_ref, @sessions.size, view.name, http3: view.http3?)
      id == 0 ? nil : id
    end

    private def start_run(view : SequencerView) : Nil
      # The project's LIVE HostOverrides instance, not a fresh `HostOverrides.load(store)`:
      # this is the one the HOST OVERRIDES pane edits and the proxy reads (Mutex-guarded), so
      # a pin added while the tab is open applies to the next collection (#367).
      engine, err = view.build_engine(!@host.session.config.insecure_upstream?, @host.session.scope,
        @host.session.host_overrides)
      unless engine
        @host.status(err || "can't collect")
        return
      end
      launch_run(view, engine)
    end

    private def launch_run(view : SequencerView, engine : Sequencer::Engine) : Nil
      # A key handled in the same tick as the exit, after stop_all: the feed is detached, so
      # nothing would ever read this run's events (RunFeed).
      return @host.status("project is closing") if @run_feed.detached?
      # Hand the engine over BEFORE anything can be sent, so ^X reaches it without waiting
      # for the next event to come back through the run block.
      view.engine = engine
      view.begin_run
      view.job_id = @host.jobs.start(:sequence, view.summary, goto: goto_for(view))
      events = @seq_events
      feed = @run_feed # see FuzzerController#start_run: keep consuming after a dropped delivery
      terminal_sent = false
      spawn(name: "gori-sequencer") do
        engine.run do |ev|
          case ev
          when Sequencer::ProgressEvent
            feed.offer(events, {view, ev})
          else
            # Done/Error is the collection's VERDICT. Once one is on the channel the rescue below
            # must not send a second: `apply_event`'s ErrorEvent arm re-finishes the run,
            # so a raise on the way out of a COMPLETED run would relabel it :error and fire
            # an error notification for work that succeeded. (`jobs.finish` keeps the first
            # terminal state, so the job itself was already safe — nothing else was.)
            terminal_sent = true if ev.is_a?(Sequencer::DoneEvent) || ev.is_a?(Sequencer::ErrorEvent)
            feed.deliver(events, {view, ev}) # Sample/Done/Error — blocking, never dropped
          end
          engine.stop if view.stop_requested? || feed.detached? # nothing reads it any more
        end
      rescue ex
        # Same shape as the Miner's, for the same two reasons: an unrescued raise here writes
        # its backtrace to the alternate screen (#411), and `jobs.finish` is only reached from
        # `apply_event`'s Done/Error arms — so a dead fiber left the bottom-bar job spinning
        # and the exit prompt counting a collection that had already stopped.
        ::Log.error(exception: ex) { "sequencer run fiber died" }
        unless terminal_sent
          view.finish_run # before the blocking send — see the Miner's sibling for why
          feed.deliver(events, {view, Sequencer::ErrorEvent.new("#{ex.class}: #{ex.message}")})
        end
      ensure
        # If no terminal event was placed on the channel (e.g. an unhandled failure
        # before any verdict was sent), clear running so the pane is not permanently wedged.
        # When terminal_sent is true, DoneEvent/ErrorEvent is already queued ahead of
        # the drain, which must call view.finish_run AFTER applying all buffered SampleEvents;
        # clearing it here prematurely stops the follow cursor ~100 samples short of the tail (#1429).
        view.finish_run unless terminal_sent
      end
      @host.status("collecting tokens in the background — watch the bottom bar / notifications")
    end

    # --- run controls ---
    def sequence_run : Nil
      return unless v = current_view
      if v.running?
        @host.status("already collecting — #{shortcut_label("sequence.stop")} to stop")
        return
      end
      drain_events
      if v.sample_count > 0
        @host.confirm("REPLACE SAMPLES",
          "Start a new collection?\nThe current #{Gori.plural(v.sample_count, "sample")} and report will be cleared.",
          confirm_label: "run", danger: false) do
          start_run(v) if @sessions.any?(&.view.same?(v)) && !v.running?
        end
      else
        start_run(v)
      end
    end

    def sequence_stop : Nil
      return unless (v = current_view) && v.running?
      v.request_stop
      @host.status("stopping…", :busy)
    end

    private def apply_event(v : SequencerView, ev : Sequencer::Event) : Nil
      case ev
      when Sequencer::SampleEvent then v.append_sample(ev.sample, @host.list_cursor_held?)
      when Sequencer::ProgressEvent
        v.apply_progress(ev.collected, ev.sent, ev.goal, ev.errors, ev.requests)
        denom = ev.goal <= 0 ? ev.collected : ev.goal
        @host.jobs.progress(v.job_id, ev.collected, denom, "#{ev.collected} tokens")
      when Sequencer::DoneEvent
        # The terminal event carries the run's FINAL counts and ProgressEvent is droppable,
        # so without this the pane could keep showing a mid-run snapshot. `goal` is not on
        # DoneEvent — `progress_goal` is the denominator the run was given, and it is what
        # `budget_exhausted?` compares against. NOT `config.goal`: that is the live-replay
        # half only, and reading it here relabelled a finished manual paste "30/500".
        v.apply_progress(ev.collected, ev.sent, v.progress_goal, v.errors_count, ev.requests)
        v.finish_run(stopped: ev.stopped)
        finish_job(v, ev)
      when Sequencer::ErrorEvent
        v.finish_run(failed: true)
        @host.jobs.finish(v.job_id, :error, ev.message)
        msg = "Sequencer: #{ev.message} on #{v.summary}"
        log_event(v, :error, msg)
        push_notification(v, :error, msg)
        @host.status("sequencer error: #{ev.message}", :error) if v.config.notify.posts_notification?(0, error: true)
      end
    end

    private def finish_job(v : SequencerView, ev : Sequencer::DoneEvent) : Nil
      return if @host.jobs.errored?(v.job_id) # an ErrorEvent already finalized this run — the
      #                                         engine's trailing DoneEvent must not log/notify success
      rep = v.report
      n = rep.usable_count
      @host.jobs.finish(v.job_id, :done, "#{n} · #{rep.rating.label.downcase}")
      tail = if ev.stopped
               " (stopped)"
             elsif v.budget_exhausted?
               " — #{v.budget_note}"
             else
               ""
             end
      msg = "Sequencer: #{Gori.plural(n, "token")} on #{v.summary} — #{rep.rating.label}#{tail}"
      # Too few tokens to grade is neither a finding nor a pass, so it is not a green check.
      level = if rep.rating.critical? || rep.rating.weak?
                :warning
              elsif rep.rating.inconclusive?
                :info
              else
                :success
              end
      log_event(v, level, msg)
      push_notification(v, level, msg, collected: n)
      @host.status(msg) if v.config.notify.posts_notification?(n)
    end

    private def push_notification(v : SequencerView, level : Symbol, msg : String, collected : Int32 = 0) : Nil
      return unless v.config.notify.posts_notification?(collected, error: level == :error)
      @host.notifications.push(level, msg, goto_for(v), source: "sequencer")
    end

    private def log_event(v : SequencerView, level : Symbol, msg : String) : Nil
      g = goto_for(v)
      # The SYMBOL, not `level.to_s`: `level` here is `:warning` for a weak run, which is the
      # NOTIFICATION centre's word (`push_notification` above is handed the same symbol) and not
      # the feed's. `insert_event`'s Symbol overload spells it — this is the producer the
      # divergence came from, and spelling it here is what let it happen.
      @host.session.store.insert_event("sequencer", "job_done", level, msg,
        goto_tab: g.try(&.tab.to_s), goto_session_id: g.try(&.session_id))
    end

    private def goto_for(v : SequencerView) : Jobs::Goto?
      tab = @sessions.find(&.view.same?(v))
      (tab && (id = tab.db_id)) ? Jobs::Goto.new(:sequencer, id) : nil
    end

    private def delete_session_row(id : Int64) : Bool
      @host.session.store.delete_sequencer_session(id)
    end

    # --- SeededToolTabs hooks ---
    private def blank_view : SequencerView
      SequencerView.new
    end

    private def stored_session?(view : SequencerView) : Bool
      !view.config.mode.manual?
    end

    private def save_positions(ids : Array(Int64)) : Bool
      @host.session.store.set_sequencer_session_positions(ids)
    end

    private def session_rows
      @host.session.store.sequencer_sessions
    end

    private def restore_tab(row) : SequencerTab
      view = SequencerView.new
      view.restore(row)
      SequencerTab.new(view, row.flow_id, row.id)
    end

    private def save_session_name(id : Int64, name : String?) : Bool
      @host.session.store.set_sequencer_session_name(id, name)
    end

    private def session_events
      @seq_events
    end

    private def close_wording : {String, String, String, String}
      {"SEQUENCER", "sequencing", "collected tokens", "sequence.reopen"}
    end

    private def update_session_row(id : Int64, v : SequencerView, cfg : String) : Bool
      @host.session.store.update_sequencer_session(id, v.target_origin, v.request_bytes, v.http2?, v.sni_override, cfg, v.name,
        http3: v.http3?)
    end
  end
end
