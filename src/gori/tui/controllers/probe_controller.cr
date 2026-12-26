require "../tab_controller"
require "../probe_view"
require "../probe_rules_view"
require "../custom_rule_overlay"
require "../../store"
require "../../probe"
require "../../settings"
require "../../hotkeys"
require "../../plural"

module Gori::Tui
  # The Probe tab: the grouped scan-issue list + a per-issue detail (affected URLs,
  # remediation, sample evidence). Owns ProbeView and drains the Session analyzer's events
  # (issue persisted → reload; active reflection → notification). Modeled on
  # IssuesController: navigation/open/filter/mode are scoped VERBS dispatched centrally;
  # only the `/` filter editing is a controller-claimed text sub-mode. The MODE and
  # set-status pickers are shell overlays (ChoicePicker), so they stay in the Runner.
  class ProbeController < TabController
    # The two fixed sub-tabs: the scan results/mode view, and the rule-management view.
    SUBTABS = ["Findings", "Rules"]

    # Per-tick ceiling on analyzer events applied on the render fiber, matching every sibling
    # drain (fuzzer/miner/sequencer/discover/oast controllers, and Runner's FLOW_DRAIN_CAP).
    # This one was uncapped, and the per-event body yields at `insert_event`, so the analyzer
    # could refill its 256-slot channel mid-loop and keep one tick going indefinitely.
    # Whatever is left over is drained on the next tick, 50 ms later.
    DRAIN_CAP = 512

    def initialize(host : Host)
      super(host)
      @probe = ProbeView.new
      @probe.set_registry(@host.session.registry)
      @probe.set_scope(@host.session.scope) # honour the lens + show its chip on the bar
      @rules = ProbeRulesView.new(@host.session.registry)
      @sub_idx = 0 # 0 = Findings · 1 = Rules
    end

    # The RULES sub-tab's list — read by specs that drive the row gestures through the view's
    # own hit-tests, the way `view` exposes the findings.
    def rules : ProbeRulesView
      @rules
    end

    def view : ProbeView
      @probe
    end

    def tab : Symbol
      :probe
    end

    # Findings drives the scan-issue verbs (Probe / ProbeDetail); Rules is its own scope so
    # none of the Findings verbs (mode/filter/open) fire there — its actions are ProbeRules verbs.
    def command_scope : Verb::Scope
      return Verb::Scope::ProbeRules if @sub_idx == 1
      @probe.detail_open? ? Verb::Scope::ProbeDetail : Verb::Scope::Probe
    end

    # Display…'s rows (#1295): whether dismissed and promoted issues are listed too, and what
    # the list folds on (`check` / `site`, or off).
    def menu_state(verb_id : String) : String?
      case verb_id
      when "probe.toggle-closed" then SpaceMenu.on_off(@probe.show_closed?)
      when "probe.toggle-group"  then @probe.grouping.label
      end
    end

    # --- fixed sub-tab strip (no ^N/^W/rename) ---
    def subtab_labels : Array(String)
      SUBTABS
    end

    def subtab_index : Int32
      @sub_idx
    end

    def subtabs_fixed? : Bool
      true
    end

    def move_subtab(dir : Int32) : Nil
      @sub_idx = (@sub_idx + dir).clamp(0, SUBTABS.size - 1)
    end

    def jump_subtab(idx : Int32) : Nil
      @sub_idx = idx if 0 <= idx < SUBTABS.size
    end

    def rules_tab? : Bool
      @sub_idx == 1
    end

    # PageUp/PageDown/Home/End: page the open issue's detail body, else the issue list.
    # Both the view's move and scroll_detail clamp (scroll_detail's ceiling lands at
    # render), so the large Home/End magnitude is safe.
    def body_scroll(delta : Int32) : Bool
      if rules_tab?
        @rules.move(delta)
      else
        @probe.detail_open? ? @probe.scroll_detail(delta) : @probe.move(delta)
      end
      true
    end

    # ⇥ / ⇧⇥ between the findings list and its preview; off either end the ring returns to
    # the tab bar. The focus-ring hook — a `key.tab?` arm in `handle_body_key` never ran (the
    # Runner claims ⇥ for the ring first), so the `↹ preview` the hint promised was mouse-only.
    def pane_advance(dir : Int32) : Bool
      # An open detail walks its own two panes — AFFECTED URLS and DESCRIPTION — and never
      # answers false. False is how a view hands focus to the tab bar, and `handle_body_key`'s
      # detail arm below only ever runs with body focus, so one ⇥ would leave the detail fully
      # drawn with every key dead (see `IssuesController#pane_advance`, the same trap). This
      # arm SWALLOWED ⇥ while the detail held one pane; now there is somewhere for it to go.
      #
      # BEFORE the Rules-tab arm, not after: `move_subtab`/`jump_subtab` only move `@sub_idx`,
      # so a detail opened on Findings is still open with Rules selected, and testing the
      # sub-tab first handed that state the very answer the rest of this method exists to stop
      # giving.
      return @probe.step_detail_focus(dir) if @probe.detail_open?
      return false if rules_tab?
      return false unless @probe.preview_enabled?
      @probe.step_preview_focus(dir)
    end

    def page_rows : Int32?
      return @rules.list_page_rows if rules_tab?
      return nil if @probe.detail_open? || (@probe.preview_enabled? && @probe.preview_focus == :preview)
      @probe.list_page_rows
    end

    def body_badge : Symbol
      # No inline text editor anywhere in this tab, so the only split is list vs drill-in.
      # `rules_tab?` has no detail of its own — its editor is a modal.
      !rules_tab? && @probe.detail_open? ? :detail : :body
    end

    def shortcut_hints(menu : HintRow::Menu? = nil) : HintRow
      return rules_hints(menu) if rules_tab?
      return HintRow.filter(@probe) if @probe.querying?
      row = HintRow.new(@host.session.registry, menu: menu)
      if @probe.detail_open?
        description = @probe.desc_focused?
        row.arrows(description ? "Read" : "URL", :primary)
        row.enter("Open") unless description
        row.verb("probe.copy", "Copy", :secondary)
        row.alternatives("probe.next-item", "probe.prev-item", "Finding", :secondary) if @probe.step_available?
        unless description
          row.verb("probe.open-flow", "Source", :secondary)
          row.verb("probe.repeater-flow", "Repeater", :extra)
        end
        row.tab(description ? "URLs" : "Description")
        row.menu_exit("Back")
      else
        finding_hints(row) if @probe.selected_row && !@probe.mode.off?
        row.verb("probe.mode", @probe.mode.off? ? "Enable" : "Mode")
        row.verb("probe.filter", "Filter")
        row.verb("probe.clear", "Clear")
        row.menu_exit("Tabs")
      end
      row
    end

    private def rules_hints(menu : HintRow::Menu?) : HintRow
      return HintRow.input("Keep", "Clear") if @rules.filter.editing?
      row = HintRow.new(@host.session.registry, menu: menu)
      if @rules.selected_row
        row.arrows("Select")
        row.verb("probe-rules.toggle", "Toggle")
        if rules_custom_selected?
          row.enter("Edit")
          row.verb("probe-rules.delete", "Delete", :secondary)
        end
      end
      row.verb("probe-rules.add", "Add")
      row.verb("probe-rules.filter", "Filter")
      row.menu_exit("Strip")
      row
    end

    private def finding_hints(row : HintRow) : Nil
      preview = @probe.preview_enabled? && @probe.preview_focus == :preview
      row.arrows(preview ? "Scroll" : "Move")
      row.enter(@probe.group_selected? ? "Expand" : "Open")
      if @probe.preview_enabled?
        preview ? row.back_tab("List") : row.tab("Preview")
      elsif @probe.group_selected?
        row.direction("left", "Fold", :secondary)
        row.verb("probe.dismiss-selected", "Dismiss all", :secondary)
        row.verb("probe.copy-issue", "Copy", :secondary)
      else
        row.verb("probe.open-evidence", "Source", :secondary)
        row.verb("probe.repeater-evidence", "Repeater", :extra)
        row.verb("probe.promote-selected", "Promote", :extra)
        row.verb("probe.dismiss-selected", "Dismiss", :extra)
        row.verb("probe.delete-selected", "Delete", :extra)
      end
    end

    def render_body(screen : Screen, rect : Rect, focus : Symbol) : Nil
      focused = focus == :body
      @probe.step_keys = step_key_labels if @probe.detail_open?
      shell = BodyChrome.shell_focused(focus, multi_pane: false)
      @subtab_start = BodyChrome.framed_body(screen, rect, shell, focus == :subtabs, SUBTABS, @sub_idx, @subtab_start,
        tab: tab, find: subtab_find_shown?, find_lit: @host.subtab_find_focused?, marked: marked_chip_set) do |content|
        if rules_tab?
          @rules.render(screen, content, focused)
        else
          endpoint = @host.session.capture_endpoint
          @probe.sync_preview(@host.session.store) # the preview's URLs, only when the cursor moved
          @probe.render(screen, content, focused: focused,
            listen: {endpoint.host, endpoint.port}, capturing: endpoint.listening)
        end
      end
    end

    # The effective chords for the item step — see HistoryController#step_key_labels for why
    # each half is read from its own verb rather than derived from the other.
    private def step_key_labels : {String, String}
      reg = @host.session.registry
      {Shortcut.direct(reg, "probe.next-item", 2) || "",
       Shortcut.direct(reg, "probe.prev-item", 2) || ""}
    end

    def handle_click(rect : Rect, mx : Int32, my : Int32) : Bool
      content = BodyChrome.content_rect(rect, tab: tab, strip: true) # inside the frame, below the sub-tab strip
      if rules_tab?
        @host.focus_body
        if row = @rules.gauge_row_at(content, mx, my)
          @rules.select_index(row)
        elsif idx = @rules.row_at(content, mx, my)
          # SELECT ONLY, like the Rewriter's and Colormarker's rule lists. A second click used
          # to toggle — the exact reflex `probe-rules.toggle` gave up its `↵` for, and for the
          # same reason: no other rule list flips a scanning rule off from a repeat gesture,
          # and here the row that answered a double-click was often a BUILT-IN, where `↵`
          # (now edit, gated to custom rules) does nothing at all. One row, two gestures, two
          # answers. `x` toggles.
          @rules.select_index(idx)
        end
        return true
      end
      if @probe.detail_open?
        rail = @probe.rail_rect(content)
        body = @probe.detail_body_rect(content)
        # A rail row: open THAT finding, staying in the drill-in. The rail shows the list, so
        # a click on it means what a click on the list means.
        if i = DrillIn.rail_row_at(rail, mx, my)
          @host.focus_body
          probe_step_item(i - @probe.rail_cursor)
          return true
        end
        # The crumb's `‹` — a real button now. Ahead of the pane hit-test, because it rides a
        # row nothing else in the drill-in claims (the frame's top edge, or the rail's
        # divider) and because "leave" must win over any stray column that also matches.
        if (c = @probe.detail_crumb) && Frame.crumb_hit_rect(body, c).try(&.contains?(mx, my))
          # Focus first, like the rail branch above and like History's and Issues' crumbs:
          # with the tab bar holding the keyboard, returning to the list without taking it
          # left ↑/↓ switching TABS over a list that looked focused.
          @host.focus_body
          probe_close
          return true
        end
        # The AFFECTED URLS list takes a caret from the pointer; the rest of the card is chrome.
        @host.focus_body
        @probe.detail_click(body, mx, my)
        return true
      end
      @host.focus_body
      if @probe.preview_enabled? && @probe.preview_at?(content, mx, my)
        @probe.set_preview_focus(:preview)
        return true
      end
      list_rect, _ = @probe.list_split(content)
      # Hit-test before leaving QL edit mode (the suggestion row shifts the list), then let a
      # row or gauge click apply the query like ↵ — Issues' `handle_click` says why.
      gauge_row = @probe.gauge_row_at(content, mx, my)
      idx = @probe.list_row_at(content, mx, my)
      @probe.stop_query if @probe.querying? && (gauge_row || idx)
      # The list's scroll gauge on the frame's right hairline — `list_row_at` excludes that
      # column, so it was the one part of the list a click could not reach.
      if row = gauge_row
        @probe.set_preview_focus(:list)
        @probe.select_index(row)
        return true
      end
      # Row 0 — the MODE band. Its chip and its `a:CLOSED` badge are drawn in the dresses this
      # codebase uses for clickable chrome and were the only two that answered nothing.
      if chip = @probe.mode_band_hit(list_rect, mx, my)
        # `probe.set-mode` lives on the Runner (it raises a picker), unlike the lens toggle.
        chip == :mode ? @host.probe_set_mode : probe_toggle_closed
        return true
      end
      if my == list_rect.y + 1 && !@probe.querying? # the filter-bar row (below the MODE band)
        @probe.start_query
        return true
      end
      return true unless idx
      @probe.set_preview_focus(:list)
      idx == @probe.selected_index ? probe_open : @probe.select_index(idx) # select-first, then open
      true
    end

    # Pointer-aware: the preview under the cursor scrolls without taking focus from the list.
    # Same `content` rect `handle_click` hit-tests with.
    def handle_wheel_at(step : Int32, mx : Int32, my : Int32, rect : Rect) : Bool
      return handle_wheel(step) if rules_tab? || @probe.detail_open?
      content = BodyChrome.content_rect(rect, tab: tab, strip: true)
      if @probe.preview_enabled? && @probe.preview_at?(content, mx, my)
        @probe.wheel_preview(step)
      else
        @probe.move_list(step)
      end
      true
    end

    def handle_wheel(step : Int32) : Bool
      if rules_tab?
        @rules.move(step)
      elsif @probe.detail_open?
        @probe.detail_wheel(step) # viewport only — ↑/↓ are the caret
      else
        @probe.move(step)
      end
      true
    end

    # Detail scroll + list preview Tab focus. List nav is verb-driven; when detail is
    # closed we claim Tab (preview) only. When open, ↑/↓ scroll the detail pane.
    # The findings `/` query bar.
    def body_takes_text? : Bool
      querying? || list_filter_editing?
    end

    def handle_body_key(ev : Termisu::Event::Key) : Bool
      key = ev.key
      if rules_tab?
        # Nav (↑/↓, j/k) + Esc→strip are controller-owned; everything else (a/e/d/x/↵ ProbeRules
        # verbs, space menu, global chords) falls through to the keymap.
        return false if ev.ctrl? || ev.alt?
        case
        when key.up?, key.lower_k?
          @rules.at_top? ? @host.request_focus(:subtabs) : @rules.move(-1)
        when key.down?, key.lower_j? then @rules.move(1)
        when key.escape?             then @host.request_focus(:subtabs)
        else                              return false
        end
        return true
      end
      return false if ev.ctrl? || ev.alt?
      if @probe.detail_open?
        return true if detail_cross_pane(ev)
        case
        when key.up?, key.lower_k?   then @probe.detail_move(-1, ev.shift?)
        when key.down?, key.lower_j? then @probe.detail_move(1, ev.shift?)
        else                              return @probe.detail_motion_key(ev) # Home/End/PgUp/PgDn, ⇧ extending
        end
        return true
      end
      false
    end

    # ↓ off the last AFFECTED URL, ↑ off the first DESCRIPTION row — the two edges where the
    # key had nowhere else to go and so did nothing at all. ⇥ is the ring, but nobody reaches
    # for ⇥ at the bottom of a list; they press ↓ again. Mirrors the crossings
    # `IssuesController` gained between RELATED and NOTES.
    #
    # BARE presses only. A ⇧arrow is a selection gesture — handing it to the other pane would
    # abandon the selection mid-extend — and `LineEdit`'s modified arrows are word motions.
    # `j`/`k` are deliberately NOT crossings: they are the vim aliases for a step within a
    # pane, and a `j` that silently changed which pane `y` copies would be the surprise this
    # is meant to remove.
    private def detail_cross_pane(ev : Termisu::Event::Key) : Bool
      return false if ev.shift? || ev.ctrl? || ev.alt?
      key = ev.key
      if key.down? && !@probe.desc_focused? && @probe.affected_at_bottom?
        @probe.focus_desc!
        return true
      end
      if key.up? && @probe.desc_focused? && @probe.desc_at_top?
        @probe.focus_affected!
        return true
      end
      false
    end

    # The `/` filter bar — a text sub-mode the shell claims before the focus ring (mirrors
    # Issues). Live filtering: every edit re-derives the visible list inside the view.
    def handle_query_key(ev : Termisu::Event::Key) : Bool
      handle_ql_bar_key(ev, @probe, :probe) { query_escape }
    end

    # esc closes the dropdown first, so opening the list to look at it never costs the typed
    # query.
    private def query_escape : Nil
      return @probe.popup_close if @probe.popup_open?
      @probe.cancel_query
    end

    def set_preedit(text : String) : Bool
      return @rules.filter.set_preedit(text) if rules_tab?
      return false unless @probe.querying?
      @probe.query_set_preedit(text)
      true
    end

    # The RULES sub-tab's own `/` bar — the shared `RowFilter`, not the FINDINGS QL bar above.
    # Three sections and ~40 rules, and the only way to reach one was to scroll past the other
    # two.
    def list_filter_editing? : Bool
      rules_tab? && @rules.filter.editing?
    end

    def handle_list_filter_key(ev : Termisu::Event::Key) : Bool
      @rules.handle_filter_key(ev)
    end

    def rules_filter : Nil
      @rules.filter.start
    end

    def querying? : Bool
      @probe.querying?
    end

    def on_enter : Nil
      refresh_from_store
    end

    # data_version moved: a commit landed — this process's own (a capture, every ~750 ms while
    # capturing, or the intercept heartbeat) or a peer's. The finding list is re-read only when
    # it actually moved (the fingerprint is what sees a peer's write); everything else on the
    # tab is cheap and is refreshed on every commit, as before.
    #
    # A moved list takes the same spacing as the tick paths: during an active scan this tick
    # and the generation poll see the same stream of writes. A peer's change that has to wait
    # is remembered by the view (`issues_moved?` is sticky until a reload), so the poll lands it.
    def on_external_change : Nil
      store = @host.session.store
      if @probe.issues_moved?(store, peers: true)
        reloaded, _ = refresh_if_moved
        return if reloaded
      end
      @probe.reload_meta(store)
      @rules.reload(store)
    end

    # Re-query the issue list from the store, unconditionally. Called from on_enter, and by
    # the two gated paths below once they know the list moved.
    # Returns whether the number of listed rows CHANGED. The caller uses that to decide
    # between a full terminal repaint and the cell diff: a row added or removed can leave a
    # stale tail the diff will not repair, but a row whose contents merely changed cannot.
    def refresh_from_store : Bool
      store = @host.session.store
      before = @probe.list_size
      @probe.reload(store)
      @rules.reload(store)
      @probe.list_size != before
    end

    # The live-refresh paths — the IssueEvent drain and the Runner's per-tick
    # `probe_generation` poll. Both fire for the SAME commit (the analyzer bumps the generation
    # and then sends its event), and the data_version tick is a third signal for it, so each
    # used to re-read the whole list: up to three reloads per tick for one write. At most one
    # reload per generation now. Returns {reloaded, row count changed}.
    #
    # And at most one per RELOAD_SPACING: an active scan commits a finding nearly every tick,
    # and a reload per tick is a list read per 50 ms on the fiber the proxy shares. The first
    # change after a quiet spell still lands at once (leading edge); the rest wait for the
    # spacing, and because the Runner calls this every tick while the tab is up, the last one
    # lands on the first tick past it (trailing edge) — no final state is ever dropped.
    def refresh_if_moved(now : Time::Instant = Time.instant) : {Bool, Bool}
      return {false, false} unless @probe.issues_moved?(@host.session.store)
      if (at = @probe.loaded_at) && now - at < RELOAD_SPACING
        return {false, false}
      end
      {true, refresh_from_store}
    end

    # See `refresh_if_moved`. Well under the data_version cadence (750 ms), and short enough
    # that a list under an active scan still reads as live.
    RELOAD_SPACING = 500.milliseconds

    # Drain the analyzer's events (called each main-loop tick from the Runner).
    # List data is primarily refreshed via Runner's Store#probe_generation poll
    # (channel events can be dropped when the buffer is full). Still refresh here so a
    # delivered IssueEvent never leaves the in-memory view behind. Returns true when
    # anything was drained (forces a redraw — badge/status even if Probe is not focused).
    #
    # The list reload is coalesced to ONE per drain and gated on Probe being the active tab,
    # because `refresh_from_store` is a full-table `probe_issues` SELECT plus filter — the
    # same cost the Runner's probe_generation poll already refuses to pay off-tab, for the
    # reason its comment gives ("repainting the whole screen up to 20 times a second" during
    # a scan). Per-event it was worse still: the reload ran once per IssueEvent, on the render
    # fiber, which is exactly what probe/event.cr's contract already says it must not do
    # ("the controller coalesces them into a single list reload per frame"). Off-tab is caught
    # up by `on_enter` — the only way into the Probe tab is `focus_tab`, which runs it.
    def drain_events : Bool
      drained = false
      needs_refresh = false
      n = 0
      events = @host.session.probe.events
      while n < DRAIN_CAP && (ev = nonblocking_event(events))
        n += 1
        drained = true
        case ev
        when Probe::IssueEvent
          needs_refresh = true
          if summary = ev.summary
            # #124: log to the AI event feed regardless of the human notification.
            @host.session.store.insert_event("probe", "issue_found", "success", "Probe: #{summary}", goto_tab: "probe")
            @host.notifications.push(:success, "Probe: #{summary}", source: "probe")
            # Status toast is visible on every tab and pairs with the list paint.
            @host.status("Probe: #{summary}") if Settings.notify_toast?
          end
        when Probe::ErrorEvent
          # Bottom bar only — a scan error is operational noise, not a result to push
          # into the notification center (#127). Still logged to the #124 event feed
          # (the AI firehose logs freely; only the human center suppresses it).
          @host.session.store.insert_event("probe", "error", "error", "Probe: #{ev.message}", goto_tab: "probe")
          @host.status("probe error: #{ev.message}", :error)
        when Probe::CompleteEvent
          # The Miner's rule (#1379): the status line answers the start toast unless the scan's
          # notify is Off. The mode gates the notification center, and Activity logs either way.
          @host.session.store.insert_event("probe", "scan_complete", "info", "Probe: #{ev.message}", goto_tab: "probe")
          @host.notifications.push(:info, "Probe: #{ev.message}", source: "probe") if ev.notify.always?
          @host.status("Probe: #{ev.message}") unless ev.notify.off?
        end
      end
      refresh_if_moved if needs_refresh && @host.active_tab == :probe
      drained
    end

    private def nonblocking_event(ch : Channel(Probe::Event)) : Probe::Event?
      poll(ch)
    rescue Channel::ClosedError
      nil
    end

    # --- ExecContext delegates (from the Runner) ---

    def probe_move(delta : Int32) : Nil
      if @probe.preview_enabled? && @probe.preview_focus == :preview
        @probe.move(delta)
        return
      end
      return @host.request_focus(:subtabs) if delta < 0 && @probe.at_top? # ↑ at top pops to the sub-tab strip
      @probe.move(delta)
    end

    # The flow behind one AFFECTED URL, and whether it is the finding's own evidence. The list
    # holds bare URLs, so only the sample and the proof can name the exchange that triggered the
    # finding; any other row gets the newest capture of that URL.
    #
    # The two need not be one URL's: the sample is the first one seen and the proof follows the
    # most severe (`Store#upsert_probe_issue`). A probe changes the query or the path, so the
    # proof is matched without its query, and one that matches no row is the sample's.
    def affected_flow(issue : Store::ProbeIssue, url : String) : {Int64, Bool}?
      store = @host.session.store
      sample = issue.sample_flow_id.try { |id| store.flow_row(id) }
      proof = issue.proof_flow_id.try { |id| store.flow_row(id) }
      endpoint = ->(u : String) { u.partition('?')[0] }
      sampled = sample.try(&.url) == url
      if proof
        proved = issue.affected.select { |u| endpoint.call(u) == endpoint.call(proof.url) }
        ours = proved.empty? || proved.any?(&.==(sample.try(&.url))) ? sampled : proved.includes?(url)
        return {proof.id, true} if ours
      end
      return {sample.id, true} if sample && sampled
      # The sample's METHOD, so a group that fired on `GET /v1/me` cannot open the `POST` to the
      # same URL (`Store#flow_id_for_url` ranks on it first).
      store.flow_id_for_url(url, issue.host, sample.try(&.method)).try { |id| {id, false} }
    end

    # ↵ on a group row expands it; on a finding it opens the detail.
    def probe_open : Nil
      return if @probe.expand_selected
      @probe.open_detail(@host.session.store)
    end

    # ←/h on a group row or one of its members: fold the group.
    def probe_collapse : Nil
      @probe.collapse_selected
    end

    # Display… → Group by: check → site → off.
    def probe_toggle_group : Nil
      by = (@probe.grouping = @probe.grouping.next)
      @host.status(by.off? ? "one row per finding" : "grouping findings by #{by.label}")
    end

    # A single-finding action on a GROUP row would have to pick one of its members at random, so
    # it refuses with the way forward instead. True when it refused.
    def refuse_group? : Bool
      return false if rules_tab? || !@probe.group_selected?
      @host.status(@probe.site_selected? ? "expand the site and pick a finding" : "expand the group and pick a host")
      true
    end

    def probe_close : Nil
      @probe.close_detail
    end

    # `⇧N`/`⇧P` inside the drill-in: open the next/previous finding WITHOUT going back to the
    # list. See HistoryController#detail_step_item for why the step exists at all. Nothing to
    # persist here — this detail is read-only.
    def probe_step_item(delta : Int32) : Nil
      return if delta.zero? || !@probe.detail_open?
      # Anchored on the finding the detail HAS OPEN, and clamped BEFORE the list is touched —
      # see IssuesController#issue_step_item for both.
      here = @probe.detail_row_index || return
      target = here + delta
      return if target < 0 || target >= @probe.row_count
      desc = @probe.desc_focused?
      # Not `move`: `move` routes to the PREVIEW pane whenever that side holds focus, and its
      # focus survives opening the detail. A step would scroll a hidden pane. By FINDING, not
      # list row: a group row is not something the detail can show.
      return @host.status("finding no longer available") unless @probe.open_finding(@host.session.store, target)
      @probe.focus_desc! if desc
    end

    def probe_delete : Nil
      return if refuse_group?
      return unless i = @probe.target_issue
      # Capture the id/code/host NOW: the confirm resolves on a later tick, and a background
      # probe_generation reload can shift the selection in between — so both the suppress and
      # the delete must target THIS issue by id, not whatever happens to be selected at confirm.
      id, code, host, title = i.id, i.code, i.host, i.title
      @host.confirm("DELETE FINDING", "Delete “#{title}” on #{host}?", confirm_label: "delete", danger: true) do
        # Suppress FIRST: delete's exec_task yields to the store writer, and an
        # in-flight Active/passive fiber can re-upsert the same (code, host) in
        # that window if suppress runs after delete.
        @host.session.probe.suppress(code, host)
        @host.status("delete NOT applied (project busy) — the finding is unchanged") unless @probe.delete_by_id(@host.session.store, id)
      end
    end

    def probe_clear : Nil
      # A toast, not a silent return. While this was menu-only the empty case was self-evident
      # — you were looking at the list you had just opened a menu over. ⇧X is pressed without
      # that, and an advertised key that answers with nothing at all reads as a key that
      # failed. `activity_clear` says the same thing for the same reason.
      return @host.status("probe: nothing to clear") if @probe.empty?
      @host.confirm("CLEAR FINDINGS", "Delete ALL Probe findings for this project?\nThis can't be undone.",
        confirm_label: "clear", danger: true) do
        if @probe.clear(@host.session.store)
          @host.session.probe.clear_suppressions
        else
          @host.status("clear NOT applied (project busy) — the findings are unchanged")
        end
      end
    end

    # `c`: toggle dismiss (open ↔ false-positive) on the open/selected issue.
    def probe_dismiss : Nil
      # A group row is every finding under it: dismiss (or re-open) the ones it shows.
      return probe_dismiss_group if @probe.group_selected?
      return unless @probe.target_issue
      was_st = @probe.toggle_dismiss(@host.session.store)
      return @host.status("finding no longer exists") unless was_st
      was, st = was_st
      return @host.status("dismiss NOT applied (project busy) — the finding is unchanged") if st == was
      # A synchronous user action → transient toast (the list updates in place too),
      # matching the rest of the app; the notification center is for async events.
      return @host.status("finding re-opened") if st.open?
      @host.status(Shortcut.expand(@host.session.registry, dismissed_toast, compact: false))
    end

    # Say the way back, with keys that work where the toast fires. On the open-only list the
    # row has just left, so the lens comes first; with closed rows already shown, or in the
    # detail (which stays open, and where the lens key is not bound), only the re-open key.
    # 46 columns at most, so the ` · ` Chrome.fit_hints cuts at only splits it below 80.
    private def dismissed_toast : String
      return "finding dismissed ({probe.dismiss} re-opens)" if @probe.detail_open?
      return "finding dismissed ({probe.dismiss-selected} re-opens)" if @probe.show_closed?
      "finding dismissed ({probe.toggle-closed} shows closed · {probe.dismiss-selected} re-opens)"
    end

    # `a`: flip the open-only ⇄ show-closed lens.
    def probe_toggle_closed : Nil
      showing = @probe.toggle_show_closed
      @host.status(showing ? "showing closed findings" : "showing open findings only")
    end

    private TRIAGE_REFUSED = "NOT applied (project busy) — the findings are unchanged"

    # Space-menu bulk actions: mute every OPEN issue sharing the targeted issue's code / host
    # (a confirm guards the mass mutation; it's reversible via show-closed + c).
    #
    # The code/host is captured NOW, before the confirm is raised, for the reason probe_delete
    # spells out one screen up — and these two mass-mutate, so getting it wrong is worse here.
    # The modal answers on a LATER tick (its action runs from on_close), and the Runner's
    # per-tick probe_generation poll is NOT gated on the overlay: a peer writer on the same
    # project (MCP probe_dismiss/probe_delete, a second gori instance, `gori run probe`) can
    # make the cursor issue leave the open-only list in between, at which point ProbeView's
    # apply_filter loses its prev_id anchor and clamps onto a DIFFERENT issue. Re-deriving the
    # group from the cursor at answer time then dismissed every open issue sharing the OTHER
    # issue's code — and the toast took its count from the re-resolved issue and its code from
    # the prompt, so one sentence reported two different groups.
    # `c` on a group row: the findings the row stands for, and nothing else.
    # `dismiss_open_by_code` and `dismiss_open_by_host` ignore the `/` query and the closed
    # lens, so they muted findings the row did not show and could never re-open a dismissed
    # group. The ids are captured before the confirm, for the reason `probe_dismiss_code` gives
    # below. Any open member → dismiss the open ones; none open (show-closed) → re-open the
    # dismissed ones. A promoted finding beside them stays promoted: re-opened, it could be
    # promoted into a second Issue. A group with nothing dismissed re-opens whole, as a single
    # row's `c` does.
    private def probe_dismiss_group : Nil
      return unless (members = @probe.selected_row.try(&.members)) && (first = members.first?)
      open = members.select(&.status.open?)
      reopen = open.empty?
      dismissed = members.select(&.status.false_positive?)
      ids = (reopen ? (dismissed.empty? ? members : dismissed) : open).map(&.id)
      verb = reopen ? "re-open" : "dismiss"
      of = @probe.site_selected? ? "on #{ProbeRow.site_label(first.host)}" : "of “#{first.code}”"
      @host.confirm("DISMISS GROUP", "#{verb.capitalize} #{Gori.plural(ids.size, "finding")} #{of}?",
        confirm_label: verb, danger: false) do
        landed, was = reopen ? {Store::Status::Open, Store::Status::FalsePositive} : {Store::Status::FalsePositive, Store::Status::Open}
        n = @host.session.store.update_probe_issue_statuses(ids, landed, from: reopen && dismissed.empty? ? nil : was)
        @probe.reload(@host.session.store)
        @host.status(n ? "#{reopen ? "re-opened" : "dismissed"} #{Gori.plural(n, "finding")} #{of}" : TRIAGE_REFUSED)
      end
    end

    def probe_dismiss_code : Nil
      return if @probe.site_selected? && refuse_group? # a site's findings share no code
      return unless code = @probe.target_code
      @host.confirm("DISMISS GROUP", "Dismiss all open “#{code}” findings?", confirm_label: "dismiss", danger: false) do
        n = ProbeController.dismiss_open_by_code(@host.session.store, @host.session.scope, code)
        @probe.reload(@host.session.store)
        @host.status(n ? "dismissed #{n} \"#{code}\" finding#{n == 1 ? "" : "s"}" : TRIAGE_REFUSED)
      end
    end

    def probe_dismiss_host : Nil
      # A site row names its host; a check's row is several of them.
      return if !@probe.site_selected? && refuse_group?
      return unless host = @probe.target_host
      @host.confirm("DISMISS GROUP", "Dismiss all open findings on #{ProbeRow.site_label(host)}?", confirm_label: "dismiss", danger: false) do
        n = ProbeController.dismiss_open_by_host(@host.session.store, host)
        @probe.reload(@host.session.store)
        @host.status(n ? "dismissed #{Gori.plural(n, "finding")} on #{ProbeRow.site_label(host)}" : TRIAGE_REFUSED)
      end
    end

    # Mute every OPEN issue carrying `code`, honouring the `s` scope lens exactly as the
    # visible list does: dismissing "all with this code" from a scoped view must not silently
    # mute issues on out-of-scope hosts the operator cannot see, and the returned count must
    # equal what was actually muted.
    #
    # Class-level and store-only on purpose. It takes the code the confirm was RAISED with, so
    # there is no cursor left for a late answer to re-read — the property this fix turns on —
    # and a spec can drive it without standing up a Runner. Counts the rows that CHANGED, nil when
    # a busy or rolled-back store wrote none.
    def self.dismiss_open_by_code(store : Store, scope : Scope?, code : String) : Int32?
      lens = scope.try(&.active?) == true ? scope : nil
      targets = store.probe_issue_rows.select do |i|
        i.code == code && i.status.open? && (lens.nil? || lens.host_in_scope?(i.host))
      end
      store.update_probe_issue_statuses(targets.map(&.id), Store::Status::FalsePositive, from: Store::Status::Open)
    end

    # Mute every OPEN issue on `host`. One bulk UPDATE rather than a per-id loop: the host is
    # a single visible row, so the scope lens — which filters BY host — already admits every
    # row this touches, and there is no cross-scope leak to guard against. Returns how many
    # were open beforehand, or nil when the batch did not commit.
    def self.dismiss_open_by_host(store : Store, host : String) : Int32?
      n = store.open_probe_issue_count(host: host)
      n if store.dismiss_probe_by_host(host)
    end

    # --- Rules sub-tab actions (ProbeRules verbs + clicks) ---

    # Whether the highlighted Rules row is a user CUSTOM rule (gates edit/delete).
    def rules_custom_selected? : Bool
      !!@rules.selected_row.try(&.custom)
    end

    # Toggle the selected rule on/off. Built-ins flip the per-project disabled set; custom rules
    # flip their persisted `enabled` flag (global in settings.json, project in the DB). Then reload
    # the view + the analyzer config (which re-scans recent flows so a re-enabled rule finds hits).
    def rules_toggle_selected : Nil
      row = @rules.selected_row
      return unless row && row.selectable?
      store = @host.session.store
      case row.kind
      when :builtin
        # Toggle to the OPPOSITE of the displayed state. Both scan-rule writers report whether
        # the toggle COMMITTED. Without this the status bar said `disabled rule "X"` while the
        # very next `reload_rules` re-drew the row as still enabled — two lines of UI
        # contradicting each other with no way to tell which was true. Same refusal as the
        # CLI/MCP twins.
        unless store.set_probe_rule_enabled(row.rule_id, !row.enabled?)
          @host.status("rule \"#{row.title}\" NOT changed (project busy)")
          return
        end
        @host.status(row.enabled? ? "disabled rule \"#{row.title}\"" : "enabled rule \"#{row.title}\"")
      when :custom
        c = row.custom.not_nil!
        on = !c.enabled
        if on && Probe::CustomRule.inert?(c.side, c.region, c.kind)
          @host.status("rule \"#{c.title}\" uses a side/region/kind this gori does not know — it stays off")
          return
        end
        # BOTH writers answer. `Settings.set_scan_rule_enabled` returns whether the section
        # reached disk — `Settings.save` refuses outright after a half-read load, and it puts
        # the array back when the write did not commit — and this branch used to throw that
        # answer away behind a comment claiming settings.json had no commit flag to read. It
        # does, `apply_custom_rule` below already acts on it, and a global scan rule the strip
        # says is off while it is still matching (or still on while it is not) is the same
        # false negative that refusal exists to prevent.
        ok = c.global? ? Settings.set_scan_rule_enabled(c.id, on) : store.set_probe_custom_rule_enabled(c.id.to_i64, on)
        unless ok
          @host.status("rule \"#{c.title}\" NOT changed (#{write_cause(c.scope)})")
          return
        end
        @host.status(on ? "enabled rule \"#{c.title}\"" : "disabled rule \"#{c.title}\"")
      else
        return
      end
      reload_rules
    end

    def rules_add : Nil
      @host.open_custom_rule_editor(nil)
    end

    # Both of these are reachable only from a selected CUSTOM rule, and both used to return
    # in silence on anything else — so `e` and `d` on a built-in were dead keys with no word
    # about why. The hint no longer promises them there (see `shortcut_hints`), but a key can still
    # be pressed on the strength of muscle memory, and a rule list that answers nothing is the
    # same "did gori see that?" moment every sibling list avoids.
    def rules_edit : Nil
      c = selected_custom_rule || return
      @host.open_custom_rule_editor(c)
    end

    # The selected CUSTOM rule, or nil with the reason on the strip. Built-ins live in code —
    # there is nothing to open and nothing to remove — so the message names that rather than
    # saying "nothing selected", which would be false: a row IS selected.
    private def selected_custom_rule : Probe::CustomRule?
      row = @rules.selected_row
      return row.custom if row && row.custom
      @host.status(row ? "built-in rules can't be edited or deleted — x turns one off" : "no rule selected")
      nil
    end

    def rules_delete : Nil
      c = selected_custom_rule || return
      # Sentence-case title, `Delete` button — the same dress every other policy-rule delete
      # wears. This one shouted "DELETE RULE" over a lowercase `delete` button, so the one
      # dialog an operator sees least often was also the one that looked unlike the rest.
      @host.confirm("DELETE PROBE RULE",
        "Delete custom rule “#{c.title}”? Existing findings from it are kept until cleared.",
        confirm_label: "delete", danger: true) do
        ok = remove_custom_rule(c.id, c.scope, @host.session.store)
        reload_rules
        # The delete answers, and dropping that answer said "deleted" over a rule that is
        # still installed and still matching — the row `reload_rules` redraws one line later
        # then contradicts the strip. `Settings.delete_scan_rule`'s own comment names the
        # stake: "an operator removing a noisy rule has to be able to trust that sentence".
        @host.status(ok ? "probe rule deleted: #{c.title}" : "rule \"#{c.title}\" NOT deleted (#{write_cause(c.scope)}) — it is still scanning")
      end
    end

    # Persist an add/edit from the overlay. Returns false (keep the form open) when invalid, or
    # when the writer for the rule's scope refused the edit — the operator's fields are the only
    # remaining copy of it. A scope change on edit moves the rule between the global library and
    # the project DB.
    def apply_custom_rule(ov : CustomRuleOverlay) : Bool
      return false unless ov.valid?
      store = @host.session.store
      if id = ov.edit_id
        # `CustomRuleOverlay.editing` sets the pair together, so a non-nil `edit_id` always
        # carries one; the fallback only keeps this branch off the "moved between libraries"
        # path for a form that somehow has an id and no origin.
        from = ov.edit_scope || ov.scope
        if ov.scope == from
          if ov.scope == "global"
            # settings.json answers the same "did it COMMIT" question as the project writer
            # below: `Settings.save` refuses outright after a half-read load, and a rolled-back
            # edit no longer stays live in `Settings.scan_rules` — so the rule the operator just
            # widened still matches on the old pattern, and saying otherwise is the same false
            # negative the project branch refuses. Same refusal, same open form.
            unless Settings.update_scan_rule(id, ov.rule_title, ov.description, ov.side, ov.region, ov.kind, ov.pattern, ov.severity.label)
              @host.status("rule \"#{ov.rule_title}\" NOT updated (settings not writable) — it still matches on the old pattern")
              return false
            end
          else
            # The project writer reports whether the edit COMMITTED. Saying "updated custom
            # rule" over a rolled-back batch leaves the operator scanning with the OLD pattern
            # believing it is the new one — a false negative they were told not to expect — so
            # refuse, and return false to keep the form open with the edits intact for a retry.
            unless store.update_probe_custom_rule(id.to_i64, ov.rule_title, ov.description, ov.side, ov.region, ov.kind, ov.pattern, ov.severity)
              @host.status("rule \"#{ov.rule_title}\" NOT updated (project busy) — it still matches on the old pattern")
              return false
            end
          end
          landed = "custom_#{from[0]}_#{id}"
        else
          # A scope change is a MOVE between the two libraries, and both halves answer. INSERT
          # FIRST: a refused insert after a committed delete loses the rule outright, while a
          # refused delete after a committed insert only leaves a duplicate — which the strip
          # can name and the operator can remove. Neither answer was read at all, so the pair
          # could do either and still report "updated custom rule".
          # The rule's on/off bit rides along. Both writers default a NEW rule to enabled and
          # the form carries no `enabled` field, so a rule the operator had turned off started
          # scanning again the moment its scope was cycled — a muted rule un-muting itself with
          # nothing on the strip to say so.
          unless landed = insert_custom_rule(ov, store, enabled: custom_rule_enabled?(id, from, store))
            @host.status("rule \"#{ov.rule_title}\" NOT moved (#{write_cause(ov.scope)}) — " \
                         "it is still #{from}")
            return false
          end
          unless remove_custom_rule(id, from, store)
            # Saved, so the form closes; the leftover is named because only the operator can
            # clear it, and until they do the same rule files findings twice.
            reload_rules
            @host.status("rule \"#{ov.rule_title}\" added to the #{ov.scope} library but the " \
                         "#{from} copy could NOT be removed (#{write_cause(from)}) — delete it there")
            return true
          end
        end
        done = "updated custom rule"
      else
        unless landed = insert_custom_rule(ov, store)
          @host.status("rule \"#{ov.rule_title}\" NOT added (#{write_cause(ov.scope)}) — " \
                       "nothing is scanning for it")
          return false
        end
        done = "added custom rule"
      end
      reload_rules
      report_saved(landed, done, edited: !ov.edit_id.nil?)
      true
    end

    # Land on the saved rule's row (`landed`, its key), the one the operator is looking for.
    # When the `/` query hides it the cursor stays where `reload` re-anchored it, and the toast
    # says why the rule is not on screen: "added custom rule" over a list that did not change
    # read as a write that never happened, while the rule was scanning every flow. Short, for
    # the 59-column status row; the remedy in words goes to the Notifications card.
    private def report_saved(landed : String, done : String, edited : Bool) : Nil
      return @host.status(done) if @rules.select_rule(landed)
      key = keys("{probe-rules.filter}")
      head = edited ? "custom rule updated" : "custom rule added"
      @host.status(head + RowFilter.hidden_suffix(key))
      @host.notifications.push(:info, "Probe: #{head}, hidden by the filter", source: "probe",
        detail: @rules.filter.hidden_detail(key))
    end

    # The new rule's row key (`CustomRule#code`), or nil when it did not reach its library.
    # Both writers report a refusal in their own dialect: `add_scan_rule` answers "" (the
    # `0_i64` of this family's id type) and `insert_probe_custom_rule` answers 0 — NOT nil —
    # for a batch that never committed, and 0 is TRUTHY in Crystal, which is the trap
    # `Probe::Triage.promote` names.
    private def insert_custom_rule(ov : CustomRuleOverlay, store : Store, enabled : Bool = true) : String?
      if ov.scope == "global"
        id = Settings.add_scan_rule(ov.rule_title, ov.description, ov.side, ov.region, ov.kind,
          ov.pattern, ov.severity.label, enabled)
        "custom_g_#{id}" unless id.empty?
      else
        id = store.insert_probe_custom_rule(ov.rule_title, ov.description, ov.side, ov.region,
          ov.kind, ov.pattern, ov.severity, enabled)
        "custom_p_#{id}" unless id == 0
      end
    end

    # Whether the rule `id` in `scope`'s library is currently ON — read so a MOVE between the
    # two libraries carries the bit instead of re-minting the rule enabled. A rule the lookup
    # cannot find keeps the insert's own default.
    private def custom_rule_enabled?(id : String, scope : String, store : Store) : Bool
      if scope == "global"
        Settings.scan_rules.find { |r| r.id == id }.try(&.enabled) != false
      else
        store.probe_custom_rules.find { |r| r.id.to_s == id }.try(&.enabled?) != false
      end
    end

    # Drop a custom rule from the library its `scope` names; whether the write committed.
    private def remove_custom_rule(id : String, scope : String, store : Store) : Bool
      scope == "global" ? Settings.delete_scan_rule(id) : store.delete_probe_custom_rule(id.to_i64)
    end

    # The cause clause for a refused write, by the library it was aimed at — the two strings
    # the edit branch above already uses, spelled once.
    private def write_cause(scope : String) : String
      scope == "global" ? "settings not writable" : "project busy"
    end

    private def reload_rules : Nil
      @rules.reload(@host.session.store)
      @host.session.probe.reload_rule_config
    end

    # --- mouse drag + double-click (see TabController#supports_drag?) ---
    # The detail's AFFECTED URLS only: the issue list selects rows, where a drag is a fast
    # repeated select and a double-click is two opens.
    def supports_drag? : Bool
      !rules_tab? && @probe.detail_open?
    end

    # The DETAIL's rect inside the drill-in. `content_rect` alone stopped being the answer
    # once the list rail could sit above it, and every detail hit-test here measures against
    # THIS — a pane drawn under the rail and clicked as though it were not there is dead.
    private def detail_inner(rect : Rect) : Rect
      @probe.detail_body_rect(BodyChrome.content_rect(rect, tab: tab, strip: true))
    end

    def handle_drag(rect : Rect, mx : Int32, my : Int32) : Nil
      return unless supports_drag?
      @probe.detail_click(detail_inner(rect), mx, my, selecting: true)
    end

    # RULES: a pair on a row opens its editor — what ↵ / `e` (`probe-rules.edit`) do, and the
    # same method, so a built-in row gets the same sentence the key gives it ("built-in rules
    # can't be edited") rather than two silent selects. Elsewhere the pair selects a word in
    # the detail's AFFECTED URLS, as before. Same `content` rect as `handle_click`.
    def handle_double_click(rect : Rect, mx : Int32, my : Int32) : Bool
      content = BodyChrome.content_rect(rect, tab: tab, strip: true)
      if rules_tab?
        return false unless idx = @rules.row_at(content, mx, my)
        @rules.select_index(idx)
        # A section header or the empty placeholder is not a rule: `select_index` refused it,
        # so acting now would edit whichever row was selected before. Decline instead.
        return false unless @rules.selected_index == idx
        rules_edit
        return true
      end
      return false unless supports_drag?
      @probe.detail_select_word(detail_inner(rect), mx, my)
    end

    # --- READ-pane delegators (the detail's read verbs + the Runner's read_* ladders) ---
    def probe_detail_readable? : Bool
      !rules_tab? && @probe.detail_open?
    end

    # The AFFECTED URL under the caret — what `probe.open-affected` navigates to.
    def probe_affected_url : String?
      return nil unless probe_detail_readable?
      @probe.affected_url
    end

    def selection_active? : Bool
      @probe.detail_selection?
    end

    def selection_text : String
      @probe.detail_copy_text
    end

    def select_line : Nil
      @probe.detail_select_line
    end

    def clear_selection : Nil
      @probe.detail_clear_selection
    end

    # A finding OR a group row — both copy (`probe_copy`).
    def probe_issue_selected? : Bool
      !rules_tab? && !@probe.detail_open? && !@probe.selected_row.nil?
    end

    # `y` wherever the tab is: the detail's URLs when the detail is open, else the issue row
    # under the cursor as a report line with its affected URLs beneath (#964's shape).
    def probe_copy : Nil
      return probe_detail_copy if probe_detail_readable?
      return unless probe_issue_selected?
      if members = @probe.selected_row.try(&.members)
        # A group: one report line per finding, the shape a single row's head line has.
        return copy_text(members.join('\n') { |m| "[#{m.severity}] #{m.title} · #{m.host}" }, "finding group")
      end
      # The list row carries only the URL COUNT; the copy wants the URLs, read fresh by id.
      return @host.status("finding no longer exists") unless issue = @probe.fresh_target_issue(@host.session.store)
      head = "[#{issue.severity}] #{issue.title} · #{issue.host}"
      copy_text(issue.affected.empty? ? head : "#{head}\n#{issue.affected.join('\n')}", "finding")
    end

    # `y`: the selected URLs, or every affected URL when nothing is selected. This list IS the
    # finding's evidence, and it had no copy at all.
    def probe_detail_copy : Nil
      return unless probe_detail_readable?
      sel = @probe.detail_selection?
      text = sel ? @probe.detail_copy_text : @probe.detail_copy_all
      return if text.empty?
      copy_text(text, sel ? nil : "all")
    end
  end
end
