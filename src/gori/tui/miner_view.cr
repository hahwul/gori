require "json"
require "./screen"
require "./theme"
require "./frame"
require "./read_pane"
require "./traffic_empty_state"
require "../host_overrides"
require "../store"
require "../miner"
require "../fuzz"
require "../repeater/flow_request"
require "./subtab_clone"
require "./viewport"
require "./row_filter"
require "./subtab_marks"
require "./seeded_session"

module Gori::Tui
  # The view for ONE mining session (a sub-tab under the Miner tab). Read-only: the
  # request + locations are chosen once in the config overlay, then the engine runs in
  # the background and this view shows live progress + the discovered parameters.
  # Panes: :summary (target/baseline/progress) and :results (findings table); :detail
  # overlays a single finding. Mirrors FuzzerView's session shape, minus the editors.
  class MinerView
    include SubtabRef # a sub-tab strip may hold a mark on this view (#683)
    include SeededSession
    PANE_ORDER = [:summary, :results]

    getter focus : Symbol
    getter config : Miner::Config

    def initialize(@registry : Verb::Registry? = nil)
      @target = ""
      @request = Bytes.empty
      @http2 = false
      @http3 = false
      @sni = ""
      @evidence = false
      @config = Miner::Config.new
      @macro_info = nil.as(Gori::RequestMacro::Info?)
      @last_synced_config = "" # last store config blob applied (reconcile equality)
      @name = nil.as(String?)
      @dirty = false

      @running = false
      @stop_requested = false
      @baseline_stable = true
      @baseline_warning = nil.as(String?)
      @baseline_note = nil.as(String?)
      @progress = Miner::Progress.new(0, 0, 0, 0, 0)
      @results = [] of Miner::Finding
      @results_rev = 0        # bumped on every change to @results — the `/` filter's memo key
      @filter = RowFilter.new # the FINDINGS `/` filter
      @vis = [] of Int32      # visible result indices, memoised over {rev, query}
      @vis_key = {-1, ""}

      @focus = :summary
      @sel = 0
      @scroll = 0
      @results_last_h = 0 # finding rows the last frame drew — the PgUp/PgDn step
      # The FINDING pane's row cursor, selection, scroll and draw-state. `line_select_only`: a row
      # is a label and a value in two columns, so selection is whole rows and the copy payload is
      # `"label  value"` (see `detail_plain`). The pane paints its own two columns, so
      # `ReadPane#render` is never called — `viewport_top` and `row_marked?` are.
      @finding = ReadPane.new(line_select_only: true)
      @job_id = 0
    end

    # Reconfigure: the next run uses `config`; findings already shown stay.
    def set_config(config : Miner::Config) : Nil
      @config = config
      @dirty = true
    end

    # Content-only clone for sub-tab Duplicate: request + config. No findings/progress.
    def duplicate_from(src : MinerView) : Nil
      @target = src.@target
      @request = src.@request.dup
      @http2 = src.@http2
      @http3 = src.@http3
      @sni = src.@sni
      @evidence = src.evidence? # the same bytes carry the same provenance
      apply_config_json(src.config_json)
      @name = SubtabClone.copy_name(src.name)
      @dirty = true
      @running = false
      @stop_requested = false
      @results.clear
      @results_rev += 1
      @filter = RowFilter.new # a clone starts with no lens of its own
      @progress = Miner::Progress.new(0, 0, 0, 0, 0)
      @sel = 0
      @scroll = 0
      @job_id = 0
    end

    def summary(max : Int32 = 32) : String
      Chrome.clip_name(SeededSession.request_summary(@request), max)
    end

    def target_origin : String
      scheme, _, port = Repeater::FlowRequest.parse_target(@target)
      "#{scheme}://#{Repeater::FlowRequest.spelled_host(@target)}:#{port}"
    end

    # Build a Repeater-ready request with the selected finding's parameter injected at
    # its discovered location. Uses the discovery canary when present (so a reflection
    # finding still echoes on re-send); otherwise a short non-empty probe value.
    def request_with_finding(f : Miner::Finding) : Bytes
      if value = f.value # …or the value it was found with, and no other does anything.
        return Miner::Inject.apply_value(@request, f.location, f.name, value)
      end
      value = f.canary.presence || "1"
      Miner::Inject.apply(@request, f.location, [{f.name, value}])
    end

    # --- focus ring ---
    def focus_pane(pane : Symbol) : Nil
      @focus = pane if PANE_ORDER.includes?(pane)
    end

    def focus_first : Nil
      @focus = :summary
    end

    def focus_last : Nil
      @focus = :results
    end

    def at_top? : Bool
      @focus == :summary
    end

    def results_at_top? : Bool
      @sel == 0
    end

    def pane_advance(dir : Int32) : Bool
      idx = PANE_ORDER.index(@focus) || 0
      nidx = idx + dir
      return false unless 0 <= nidx < PANE_ORDER.size
      @focus = PANE_ORDER[nidx]
      true
    end

    # --- results nav ---
    def results_move(d : Int32) : Nil
      n = visible.size
      return if n == 0
      @sel = (@sel + d).clamp(0, n - 1)
    end

    # The PgUp/PgDn step: the finding rows the last frame drew, minus two of overlap.
    def results_page_rows : Int32
      {@results_last_h - 2, 1}.max
    end

    def open_detail : Nil
      return if visible.empty?
      @finding.reset
      @focus = :detail
    end

    # --- the FINDINGS `/` filter -------------------------------------------------------------
    # A lens over `@results`: `visible` is the list the cursor, the draw loop and the
    # hit-tests walk; `@results` itself is what the engine appends to and what `found_count`
    # reports.
    getter filter : RowFilter

    def filter_start : Nil
      close_detail if @focus == :detail
      focus_pane(:results)
      @filter.start
    end

    def handle_filter_key(ev : Termisu::Event::Key) : Bool
      prev = visible[@sel]?
      @filter.handle_key(ev)
      @sel = (prev && visible.index(prev)) || @sel.clamp(0, {visible.size - 1, 0}.max)
      true
    end

    private def visible : Array(Int32)
      key = {@results_rev, @filter.query}
      return @vis if key == @vis_key
      @vis = (0...@results.size).select { |i| @filter.matches?(result_haystack(@results[i])) }
      @vis_key = key
      @vis
    end

    private def result_haystack(f : Miner::Finding) : String
      "#{f.label} #{f.location.label} #{f.evidence.label} #{f.confidence.label} #{f.canary}"
    end

    # {bar, list} for the FINDINGS card's interior — the bar takes the first row only while
    # shown. One derivation for the render and both hit-tests.
    private def results_bands(res : Rect) : {Rect?, Rect}
      inner = res.inset(1, 1)
      return {nil, inner} unless @filter.shown? && inner.h > 0
      {Rect.new(inner.x, inner.y, inner.w, 1), Rect.new(inner.x, inner.y + 1, inner.w, inner.h - 1)}
    end

    def detail_move(d : Int32, selecting : Bool) : Nil
      with_finding { @finding.move(d, 0, selecting: selecting) }
    end

    def detail_wheel(d : Int32) : Nil
      with_finding { @finding.scroll_view(d) }
    end

    def detail_motion_key(ev : Termisu::Event::Key) : Bool
      return false if selected_finding.nil?
      sync_finding
      @finding.motion_key(ev)
    end

    def detail_select_line : Nil
      with_finding { @finding.select_line }
    end

    def detail_clear_selection : Nil
      @finding.clear_selection
    end

    def detail_selection? : Bool
      @finding.selection?
    end

    def detail_copy_text : String
      return "" if selected_finding.nil?
      sync_finding
      @finding.copy_text
    end

    def detail_copy_all : String
      return "" if selected_finding.nil?
      sync_finding
      @finding.copy_all
    end

    # The FINDING card's interior — the rect `render_detail` draws into.
    def detail_body(rect : Rect) : Rect
      rect.inset(2, 1)
    end

    def detail_click(rect : Rect, mx : Int32, my : Int32, selecting : Bool = false) : Nil
      body = detail_body(rect)
      return if body.empty?
      with_finding { @finding.click(body, mx, my, selecting) }
    end

    def close_detail : Nil
      @focus = :results
    end

    # --- run state ---
    def running? : Bool
      @running
    end

    # The running engine, so ^X can reach it directly. Set by MinerController before the run
    # fiber is spawned; mirrors `DiscoverRun#engine`, the one tab whose stop was already prompt.
    property engine : Miner::Engine? = nil

    def stop_requested? : Bool
      @stop_requested
    end

    # Stop NOW, not at the next event. The flag alone reached the engine only through
    # `engine.stop if view.stop_requested?` inside the controller's `engine.run { }` block, so
    # it took effect only when the next event arrived. `Baseline#calibrate` runs before the
    # first event and fires its probes concurrently when the run is unpaced — so a ^X there
    # stopped nothing and the mine then started anyway (P4: the operator decides what leaves).
    def request_stop : Nil
      @stop_requested = true
      @engine.try(&.stop)
    end

    def begin_run : Nil
      @running = true
      @stop_requested = false
      @stopped = false
      @results.clear
      @results_rev += 1
      @sel = 0
      @progress = Miner::Progress.new(0, 0, 0, 0, 0)
      @baseline_warning = nil
      @baseline_note = nil
      @baseline_stable = true
    end

    # `stopped` is the engine's own word (`Miner::DoneEvent#stopped`): the operator halted
    # the run, so what it tested is a prefix of the wordlist and its result is not a verdict.
    def finish_run(stopped : Bool = false) : Nil
      @running = false
      @stopped = stopped
    end

    getter? stopped : Bool = false

    # "817 of 1300 names" (or `checks`: `Miner::Progress#unit`), for the surfaces that report a run halted part-way.
    def tested_note : String
      return "no names yet" if @progress.names_total == 0 # stopped during the baseline
      "#{@progress.names_done} of #{@progress.names_total} #{@progress.unit}"
    end

    def apply_progress(p : Miner::Progress) : Nil
      @progress = p
    end

    # A FINISHED mine that left candidate names untested because the request cap ran out.
    # Derived rather than carried, the way `gori run mine` and MCP derive it: the engine
    # already publishes both halves on `Miner::Progress`. Guarded on `max_requests` being
    # set so a run STOPPED by hand (^X) is not relabelled as a budget hit.
    def budget_exhausted? : Bool
      return false if @running || @stopped
      return false unless @config.max_requests
      # Asked of the engine when there is one: names left over with a cap SET is not a spent
      # budget (an unreachable baseline leaves them all).
      return false if @engine.try(&.budget_exhausted?) == false
      @progress.names_total > 0 && @progress.names_done < @progress.names_total
    end

    # "N of M names untested" — what a budget-halted mine actually did, for the surfaces
    # that would otherwise say "0 found" over a wordlist it never opened.
    def budget_note : String
      "budget exhausted · #{@progress.names_total - @progress.names_done} of " \
      "#{@progress.names_total} #{@progress.unit} #{@progress.passes > 1 ? "not made" : "untested"} — raise max requests to finish"
    end

    def apply_baseline(ev : Miner::BaselineEvent) : Nil
      @baseline_stable = ev.stable
      @baseline_warning = ev.warning
      @baseline_note = ev.note
    end

    def append_finding(f : Miner::Finding) : Nil
      @results << f
      @results_rev += 1
    end

    def found_count : Int32
      @results.size
    end

    def selected_finding : Miner::Finding?
      src = visible[@sel]?
      src ? @results[src]? : nil
    end

    # --- engine ---
    # Build an engine ready to run, or {nil, error}. `scope` becomes the interactive
    # `Gori::Outbound` decision the sender dials through: no up-front allowlist gate (the
    # operator typed this target), but Sandbox mode and explicit EXCLUDE rules hard-block
    # every send — the same protection Discover already applies per-request.
    # `overrides` is the project's hostname overrides (the Project tab's HOST OVERRIDES
    # pane). It has NO default on purpose: the Miner tab ignored them for as long as the
    # tab has existed (#367), which pinned a host to a staging IP everywhere except here,
    # so a call site that forgets them again has to be a compile error.
    #
    # `project` is the project the run's request-time macro reads its Repeater sessions from
    # (#1350) — passed in like `overrides`, since only a surface can reach a store. Defaulted
    # because most callers have no macro to read for.
    def build_engine(verify : Bool, scope : Gori::Scope,
                     overrides : Gori::HostOverrides?,
                     project : Gori::Store? = nil) : {Miner::Engine?, String?}
      # @request / @target keep their `$VAR` tokens (that is what gets persisted and what
      # the operator sees); Miner::Plan expands both exactly once, at build time — unless
      # these bytes are EVIDENCE, in which case it expands neither and refuses neither.
      # A flow-seeded mine of `?$filter=…&$top=10` was refused outright ("unresolved env
      # $filter, $top"), and once the operator followed that advice every probe went out
      # with the PARAMETER NAMES rewritten. `gori run mine --flow N` never did either.
      options = Miner::PlanOptions.new(String.new(@request), evidence: @evidence,
        target: @target, http2: @http2 && !@http3, http3: @http3,
        locations: @config.locations, config: @config, verify: verify, sni: sni_override,
        overrides: overrides, project: project)
      @macro_info = nil # a failed build must not leave the last run's macro
      plan = Miner::Plan.build(options, Gori::Outbound.interactive(scope))
      @macro_info = plan.request_macro_info
      {plan.engine, nil}
    rescue ex : Miner::PlanError
      {nil, mine_plan_error(ex)}
    rescue ex : Gori::Error
      # `RequestMacro::Error` names its own step and remedy in words that read the same on every
      # surface; a "config error:" prefix would only bury them.
      {nil, ex.message || "the run could not be built"}
    rescue ex
      {nil, "config error: #{ex.message}"}
    end

    # The Miner tab's wording for a plan this view's state can't produce. The builder
    # reports the machine-readable `reason`; the sentence (and the pane it points at) is ours.
    private def mine_plan_error(ex : Miner::PlanError) : String
      # The HTTP/3 refusal (#825) reuses BadTarget, whose sentence would send the operator to
      # the URL syntax; it is asked first.
      if why = ex.http3_refusal
        return Fmt.h3_refusal(why)
      end
      case ex.reason
      in Miner::PlanError::Reason::NoTarget, Miner::PlanError::Reason::BadTarget
        "invalid target — use scheme://host[:port]/path"
      in Miner::PlanError::Reason::NoLocations
        (why = ex.detail) ? "no selected location applies to this request — #{why}" : "no locations selected"
      in Miner::PlanError::Reason::Wordlist
        "wordlist error: #{ex.detail}"
      in Miner::PlanError::Reason::NoNames
        "wordlist is empty"
      in Miner::PlanError::Reason::UnresolvedEnv
        Tui.unresolved_env_status(ex.detail)
      in Miner::PlanError::Reason::HookArgv
        "hook command does not parse: #{ex.detail}"
      end
    end

    # --- config (de)serialization (opaque JSON in miner_sessions.config) ---
    def config_json : String
      JSON.build do |j|
        j.object do
          j.field "locations" do
            j.array { @config.locations.each { |l| j.string l.label } }
          end
          j.field "concurrency", @config.concurrency
          j.field "max_requests", @config.max_requests
          # Absent when unpaced, so every older row serialises byte-for-byte as before.
          if rps = @config.rps
            j.field "rps", rps
          end
          # Absent while the request's method decides, which an older row left it to as well.
          if values = @config.values
            j.field "values", values
          end
          j.field "notify", @config.notify.token
          j.field "keep_alive", @config.keep_alive?
          j.field "cachebuster", @config.cachebuster?
          j.field "stability_rounds", @config.stability_rounds
          j.field "confirm_rounds", @config.confirm_rounds
          j.field "buckets" do
            j.object { @config.bucket_size.each { |k, v| j.field k.label, v } }
          end
          if w = @config.user_wordlist
            j.field "user_wordlist", w
          end
          # The request-time macro (#1350). Absent for a mine without one, so every older row
          # and every macro-less session serialises byte-for-byte as before.
          if m = @config.request_macro
            j.field "request_macro" do
              m.to_json(j)
            end
          end
        end
      end
    end

    # What the request-time macro does to the run just built (#1350) — the steps, the cadence,
    # and the parallelism it leaves. nil for a mine with none. Read by the controller for the
    # run-start line.
    def macro_info : Gori::RequestMacro::Info?
      @macro_info
    end

    private def apply_config_json(s : String) : Nil
      return if s.strip.empty?
      any = JSON.parse(s)
      if locs = any["locations"]?.try(&.as_a?)
        parsed = locs.compact_map { |x| Miner::Location.parse?(x.as_s? || "") }
        @config.locations = parsed unless parsed.empty?
      end
      Settings.int_field(any, "concurrency").try { |n| @config.concurrency = n }
      # Absent (an older row) reads as nil ⇒ uncapped, which is what those runs were.
      @config.max_requests = any["max_requests"]?.try(&.as_i64?)
      @config.rps = any["rps"]?.try { |v| v.as_f? || v.as_i64?.try(&.to_f) }.try { |r| r if r > 0 && r.finite? }
      @config.values = any["values"]?.try(&.as_a?).try { |list| list.compact_map(&.as_s?) }
      any["notify"]?.try(&.as_s?).try { |mode| Miner::NotifyMode.parse?(mode) }.try { |m| @config.notify = m }
      # `!= false`, not `|| false`: a session persisted before this key existed has no
      # `keep_alive` field at all, and reading a missing key as "off" would silently opt an
      # old session out of the default the overlay shows it as having.
      @config.keep_alive = any["keep_alive"]?.try(&.as_bool?) != false
      # `!= false` for the same reason as `keep_alive`: a session persisted before this key existed
      # has no `cachebuster` field, and reading its absence as "off" would silently opt an old
      # session out of the safe default it ran under.
      @config.cachebuster = any["cachebuster"]?.try(&.as_bool?) != false
      Settings.int_field(any, "stability_rounds").try { |n| @config.stability_rounds = n.clamp(Miner::Config::STABILITY_ROUNDS) }
      Settings.int_field(any, "confirm_rounds").try { |n| @config.confirm_rounds = n.clamp(Miner::Config::CONFIRM_ROUNDS) }
      if buckets = any["buckets"]?.try(&.as_h?)
        buckets.each_key do |k|
          loc = Miner::Location.parse?(k)
          val = Settings.int_field(buckets, k)
          @config.bucket_size[loc] = val if loc && val
        end
      end
      any["user_wordlist"]?.try(&.as_s?).try { |w| @config.user_wordlist = w }
      @config.request_macro = Gori::RequestMacro::Spec.from_json?(any["request_macro"]?)
    rescue
      # malformed persisted config → keep defaults
    end

    # --- rendering ---
    # The {summary, results} rects for `rect`, TILING it exactly. ONE derivation, shared by
    # `render` and `pane_at`, so the hit-test cannot drift from the drawn geometry.
    #
    # Both heights were floored at 1 with no ceiling at the container, so on a 1-row body
    # the results card was placed at `rect.y + 1` — a whole row outside the rect this view
    # was handed, which nothing repaints. The floor is now capped at what the container
    # granted and a zero-row pane is declined instead of being given a row it doesn't have.
    private def pane_rects(rect : Rect) : {Rect, Rect}
      # Before the first run the card has no progress to show (see #render_summary) and,
      # with no baseline notice either, holds three lines: FINDINGS takes the rest.
      sum_h = {rect.h // 3, never_run? && !@baseline_warning && !@baseline_note ? 5 : 8}.min
      sum_h = rect.h - 3 if sum_h > rect.h - 3
      sum_h = { {sum_h, 1}.max, rect.h }.min
      {Rect.new(rect.x, rect.y, rect.w, sum_h),
       Rect.new(rect.x, rect.y + sum_h, rect.w, {rect.h - sum_h, 0}.max)}
    end

    def render(screen : Screen, rect : Rect, focused : Bool) : Nil
      return if rect.empty?
      return render_detail(screen, rect, focused) if @focus == :detail
      sum_rect, res_rect = pane_rects(rect)
      render_summary(screen, sum_rect, focused && @focus == :summary)
      render_results(screen, res_rect, focused && @focus == :results) unless res_rect.empty?
    end

    private def render_summary(screen : Screen, rect : Rect, focused : Bool) : Nil
      # No border TITLE: this card is the tab itself, and the tab bar plus the sub-tab strip
      # directly above it already say so — `MINER` here was the third printing of the word.
      # The FINDINGS card below keeps its title: it names a pane, not the tab.
      Frame.card(screen, rect, border: focused ? Theme.focus_gold : Theme.border, bg: Theme.bg)
      # Run control on the border: while mining a lit ` STOP `, otherwise a muted
      # ` ^R:MINE ` (run / re-run) — so both chords stay in view once findings fill the
      # pane. A state-swapping badge, not a boolean toggle: the chord itself changes.
      Frame.toggle_badge(screen, rect.right - 1, rect.y, rect.x + 2, @running ? "STOP" : "MINE", @running)
      x = rect.x + 2
      y = rect.y + 1
      # Guarded like every line below it: on a 1-2 row card `rect.y + 1` is the bottom
      # border row or past the card entirely, and this line alone was unconditional.
      screen.text(x, y, summary(rect.w - 4), Theme.text_bright, Theme.bg, Attribute::Bold) if y < rect.bottom - 1
      y += 1
      screen.text(x, y, target_origin, Theme.muted, Theme.bg, width: rect.w - 4) if y < rect.bottom - 1
      y += 1
      locs = @config.locations.map(&.label).join(", ")
      screen.text(x, y, "scope: #{locs}", Theme.text, Theme.bg, width: rect.w - 4) if y < rect.bottom - 1
      # A mine that never ran has no bar and no tally: a lone `—` over `found 0 · 0/0 names`
      # read as a result. FINDINGS below says "no run yet".
      unless never_run?
        y += 1
        screen.text(x, y, progress_bar(rect.w - 4), Theme.accent, Theme.bg) if y < rect.bottom - 1
        y += 1
        if y < rect.bottom - 1
          # ` · stopped` standing, like the Fuzzer's RESULTS border: the ^X toast is gone by the
          # next keypress, and a partial bar beside its findings read as a mine still to finish.
          ending = stopped? ? " · stopped" : ""
          untested = @progress.names_untested > 0 ? " · #{@progress.names_untested} untested" : ""
          line = "found #{@progress.found} · #{@progress.names_done}/#{@progress.names_total} #{@progress.unit}#{untested} · #{@progress.sent} sent · #{@progress.errors} err#{ending}"
          screen.text(x, y, line, Theme.muted, Theme.bg, width: rect.w - 4)
        end
      end
      render_notices(screen, rect, x, y + 1)
    end

    # The card's tail: the budget note, the baseline WARNING, and — separately, and not drawn
    # as a warning — the baseline NOTE. Each takes the next row only if one is left, so a
    # short card drops the least important first.
    private def render_notices(screen : Screen, rect : Rect, x : Int32, y : Int32) : Nil
      if budget_exhausted? && y < rect.bottom - 1
        screen.text(x, y, budget_note, Theme.yellow, Theme.bg, width: rect.w - 4)
        y += 1
      end
      if (w = @baseline_warning) && y < rect.bottom - 1
        screen.text(x, y, "⚠ #{w}", Theme.yellow, Theme.bg, width: rect.w - 4)
        y += 1
      end
      # Not a caveat and not painted like one: this says the COMPARISON changed shape, which is
      # how an ordinary page that reacts to unknown parameters gets mined at all.
      if (n = @baseline_note) && y < rect.bottom - 1
        screen.text(x, y, n, Theme.muted, Theme.bg, width: rect.w - 4)
      end
    end

    private def never_run? : Bool
      !@running && @progress.names_total <= 0
    end

    private def progress_bar(w : Int32) : String
      total = @progress.names_total
      return "—" if total <= 0
      filled = ((@progress.names_done.to_f / total) * w).to_i.clamp(0, w)
      "#{"█" * filled}#{"░" * (w - filled)}"
    end

    private def render_results(screen : Screen, rect : Rect, focused : Bool) : Nil
      vis = visible
      Frame.card(screen, rect, "FINDINGS", border: Frame.pane_border(focused), bg: Theme.bg)
      @filter.render_label(screen, Frame.after_title(rect, "FINDINGS"), rect.y, RowFilter.label_limit(rect), @results.size, key: {@registry, "mine.filter"})
      Frame.border_meta(screen, rect, "FINDINGS", @filter.active? ? "#{vis.size}/#{@results.size}" : @results.size.to_s)
      bar, inner = results_bands(rect)
      @filter.render_bar(screen, bar) if bar
      # A card under 3 rows has no interior — `inset` floors the height at 0 but keeps
      # `inner.y` one row down, so an unguarded placeholder lands OUTSIDE the pane.
      return if inner.h <= 0 || inner.w <= 0
      if @results.empty?
        # Distinguish never-run from a completed run that found nothing, using the
        # same signal the status line does (names_total > 0 ⇒ a run happened).
        # "no hidden parameters found" over a wordlist the budget never opened is the one
        # claim this pane must not make — it did not look. Both REPORTING states therefore keep
        # their own line: they are claims about a run that happened, and an onboarding card in
        # their place would read as "nothing has happened here", which is the opposite.
        if !@running && @progress.names_total > 0
          render_nothing_found(screen, inner)
          return
        end
        # Never run, or in flight — the two states the Fuzzer answers with a card. This pane
        # answered them with `no run yet — ^R to mine`, one grey line, for the identical moment
        # its sibling one tab over drew a figure and a card.
        TrafficEmptyState.render(screen, inner, variant: :miner_results, running: @running)
        return
      end
      if vis.empty? # results exist, none match the query
        screen.text(inner.x + 1, inner.y, @filter.no_match_line("findings"), Theme.muted, Theme.bg, width: {inner.w - 2, 0}.max)
        return
      end
      header_row(screen, inner)
      cap = inner.h - 1
      @results_last_h = cap
      ensure_visible(cap)
      cap.times do |i|
        idx = @scroll + i
        break if idx >= vis.size
        draw_result(screen, inner, vis[idx], idx == @sel, inner.y + 1 + i, focused)
      end
      # Gauge over the rows region (below the header), aligned to what @scroll windows.
      Frame.scroll_gauge(screen, Rect.new(inner.x, inner.y + 1, inner.w, cap), vis.size, @scroll, focused, native_click: true) do |pos|
        select_result_row(pos.row)
        @scroll = pos.top
      end
    end

    # A finished run with no findings: how far it got, and — only when it looked at every name,
    # the one run that can claim absence — what that absence cannot cover, wrapped into the rows left.
    private def render_nothing_found(screen : Screen, inner : Rect) : Nil
      msg = if budget_exhausted?
              "none found in the #{tested_note} the budget allowed"
            elsif stopped?
              "stopped: none found in the #{tested_note} tried"
            elsif @progress.names_untested > 0
              # Their probes failed (a timeout, a rate limit): not looked at, so not absent.
              "none found · #{@progress.names_untested} of #{@progress.names_total} #{@progress.unit} not #{@progress.asked} (probes failed)"
            else
              "no hidden parameters found"
            end
      screen.text(inner.x + 1, inner.y, msg, Theme.muted, Theme.bg)
      # The same gate `gori run mine` and MCP hold: a run cut short by an error (an unreachable
      # baseline ends with no name tested) did not look, so it has no absence to qualify.
      return if budget_exhausted? || stopped? || @progress.names_done < @progress.names_total
      return if @progress.names_untested > 0
      note = NoteDetailOverlay.wrap_text("Note: #{nothing_found_note}.", {inner.w - 2, 1}.max)
      note.first({inner.h - 2, 0}.max).each_with_index do |row, i|
        screen.text(inner.x + 1, inner.y + 2 + i, row, Theme.muted, Theme.bg)
      end
    end

    private def nothing_found_note : String
      return "#{Miner.nothing_found_note([] of String)} (the values row in the options)" unless engine = @engine
      return engine.nothing_found_note unless values = engine.values_to_try
      # Any value that the popup's row does not offer is typed on a command line.
      offered = (values - MineConfigOverlay::VALUE_CHOICES.last).empty?
      "#{engine.nothing_found_note} (#{offered ? "the values row in the options" : "gori run mine --values"})"
    end

    private def header_row(screen : Screen, inner : Rect) : Nil
      screen.text(inner.x + 2, inner.y, "PARAMETER", Theme.muted, Theme.bg)
      screen.text(inner.x + name_w(inner) + 3, inner.y, "WHERE", Theme.muted, Theme.bg)
      screen.text(inner.x + name_w(inner) + 13, inner.y, "EVIDENCE", Theme.muted, Theme.bg)
      screen.text(inner.x + name_w(inner) + 24, inner.y, "CONF", Theme.muted, Theme.bg)
    end

    private def name_w(inner : Rect) : Int32
      {inner.w - 38, 12}.max
    end

    private def draw_result(screen : Screen, inner : Rect, idx : Int32, sel : Bool, py : Int32, focused : Bool) : Nil
      f = @results[idx] # `idx` is the SOURCE index; `sel` was decided over the visible list
      bg = sel ? (focused ? Theme.accent_bg : Theme.selection_dim) : Theme.bg
      screen.fill(Rect.new(inner.x, py, inner.w, 1), bg)
      screen.cell(inner.x, py, sel ? '▎' : ' ', Theme.accent, bg)
      nw = name_w(inner)
      screen.text(inner.x + 2, py, f.label, sel ? Theme.text_bright : Theme.text, bg, width: nw)
      screen.text(inner.x + nw + 3, py, f.location.label, Theme.accent, bg, width: 9)
      screen.text(inner.x + nw + 13, py, f.evidence.label, Theme.text, bg, width: 10)
      cc = f.confidence.confirmed? ? Theme.green : Theme.yellow
      screen.text(inner.x + nw + 24, py, f.confidence.confirmed? ? "yes" : "tent", cc, bg)
    end

    # `cap` is the rows region — `inner.h - 1`, the column header above it is not scrolled —
    # and `@results` is what the draw loop walks.
    private def ensure_visible(cap : Int32) : Nil
      @scroll = Viewport.scroll_to_show(@sel, @scroll, cap, visible.size)
    end

    private def render_detail(screen : Screen, rect : Rect, focused : Bool) : Nil
      Frame.card(screen, rect, "FINDING", border: focused ? Theme.focus_gold : Theme.border, bg: Theme.bg)
      inner = rect.inset(2, 1)
      return if inner.h <= 0 || inner.w <= 0 # see render_results: no interior to draw into
      f = selected_finding
      unless f
        screen.text(inner.x, inner.y, "no finding selected", Theme.muted, Theme.bg)
        return
      end
      lines = detail_lines(f)
      sync_finding
      top = @finding.viewport_top(inner.h)
      inner.h.times do |i|
        li = top + i
        break if li >= lines.size
        lbl, val, color = lines[li]
        y = inner.y + i
        bg = focused && @finding.row_marked?(li) ? Theme.accent_bg : Theme.bg
        screen.fill(Rect.new(inner.x, y, inner.w, 1), bg) if bg != Theme.bg
        screen.text(inner.x, y, lbl, Theme.muted, bg)
        screen.text(inner.x + 12, y, val, color, bg, width: inner.w - 12)
      end
      Frame.scroll_gauge(screen, inner, lines.size, top, focused) { |pos| @finding.seek_scrollbar(pos.top) }
    end

    # ONE field row projected to ONE line of text — the copy payload, 1:1 with the screen rows.
    private def detail_plain(row : {String, String, Color}) : String
      "#{row[0]}  #{row[1]}"
    end

    # Point the row cursor at the selected finding's fields. Idempotent, so every gesture and
    # every verb can call it and none can act on a pane sourced from another finding.
    private def sync_finding : Nil
      f = selected_finding
      unless f
        @finding.source(0, ->(_i : Int32) { "" })
        return
      end
      ls = detail_lines(f)
      @finding.source(ls.size, ->(i : Int32) { detail_plain(ls[i]) })
    end

    private def with_finding(&) : Nil
      return if selected_finding.nil?
      sync_finding
      yield
    end

    private def detail_lines(f : Miner::Finding) : Array({String, String, Color})
      [
        {"parameter", f.name, Theme.text_bright},
        {"location", f.location.label, Theme.accent},
        {"evidence", f.evidence.label, Theme.text},
        {"confidence", f.confidence.label, f.confidence.confirmed? ? Theme.green : Theme.yellow},
        f.value.try { |value| {"value", value, Theme.text_bright} } || {"canary", f.canary || "—", Theme.muted},
        {"status", f.status.try(&.to_s) || "—", Theme.text},
        {"len Δ", f.delta.to_s, Theme.text},
        {"target", target_origin, Theme.muted},
      ]
    end

    # --- click hit-test ---
    # Derived from `pane_rects`, the same tiling `render` draws into, so the two cannot
    # drift; it also used to skip the ceiling `render` skipped, agreeing with a results
    # card placed outside the container.
    def pane_at(rect : Rect, mx : Int32, my : Int32) : Symbol?
      return nil unless rect.contains?(mx, my)
      return :detail if @focus == :detail
      sum_rect, res_rect = pane_rects(rect)
      return :results if res_rect.contains?(mx, my)
      sum_rect.contains?(mx, my) ? :summary : nil
    end

    # Mouse: the findings index under a click, or nil (outside the pane, on the header row,
    # or past the last populated row). Mirrors render_results' inset → header → @scroll+i.
    # The pane drew a cursor and moved it with ↑/↓ and the wheel from the start; only the
    # pointer had no way to place it, so a click landed on a row and selected nothing.
    def results_row_at(rect : Rect, mx : Int32, my : Int32) : Int32?
      return nil if @focus == :detail || @results.empty?
      _, res = pane_rects(rect)
      return nil if res.empty? || !res.contains?(mx, my)
      _, inner = results_bands(res)
      return nil if inner.h <= 0 || inner.w <= 0
      i = my - (inner.y + 1) # rows start one line below the header
      return nil if i < 0 || i >= {inner.h - 1, 0}.max
      idx = @scroll + i
      idx < visible.size ? idx : nil # a VISIBLE index — what @sel holds
    end

    # The row a click on the scroll gauge asks for. The gauge rides the frame's right hairline,
    # one column outside the list rect, so `row_at` cannot answer it — and `@scroll` here is
    # DERIVED from the selection, so the answer is a selection. See `Frame.scroll_gauge_row`.
    def results_gauge_row(rect : Rect, mx : Int32, my : Int32) : Int32?
      return nil if @focus == :detail
      _, res = pane_rects(rect)
      return nil if res.empty?
      _, inner = results_bands(res)
      return nil if inner.h <= 0 || inner.w <= 0
      # Rows start one line below the header — the band the draw hands the gauge.
      Frame.scroll_gauge_row(Rect.new(inner.x, inner.y + 1, inner.w, inner.h - 1),
        visible.size, mx, my)
    end

    def select_result_row(idx : Int32) : Nil
      @sel = idx.clamp(0, {visible.size - 1, 0}.max)
    end

    def results_selected_index : Int32
      @sel
    end

    # Hit-test the MINER card's run control. It is drawn in the same dress as the Repeater's
    # ` SEND ` and the Fuzzer's ` RUN `, both of which answer a click; this one and its
    # Sequencer/Discover twins did not. Geometry mirrors render_summary exactly.
    def summary_chrome_hit(rect : Rect, mx : Int32, my : Int32) : Symbol?
      return nil if @focus == :detail
      sum, _ = pane_rects(rect)
      return nil if sum.empty?
      Frame.right_badge_hit(mx, my, sum.y, sum.right - 1, sum.x + 2,
        [{:run, @running ? "STOP" : "MINE"}] of {Symbol, String})
    end
  end
end
