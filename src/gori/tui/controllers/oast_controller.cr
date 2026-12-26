require "../tab_controller"
require "../screen"
require "../theme"
require "../frame"
require "../traffic_empty_state"
require "../highlight"
require "../clipboard"
require "../read_pane"
require "../text_field"
require "../../markdown"
require "../../store"
require "../../settings"
require "../../oast"
require "../../oast/provider_config"
require "../../oast/sessions"
require "../oast_provider_overlay"
require "../oast_provider_picker"
require "../oast_session_picker"
require "../viewport"

module Gori::Tui
  # The OAST tab: register out-of-band payload URLs and watch the DNS/HTTP/SMTP callbacks
  # they draw. ONE controller owns the shared state (providers, live listeners, callback
  # history) behind two fixed sub-tabs — Callbacks (default) and Providers — since both
  # sub-tabs are views of the SAME data (unlike Target, which composes two independent
  # child controllers). Listening is a background job: a poll fiber per session feeds the
  # `@oast_events` channel drained each tick; callbacks persist so history survives restart.
  # No auto-resume — sessions load on enter but polling only restarts on an explicit action.
  class OastController < TabController
    SUBS          = ["Callbacks", "Providers"]
    DRAIN_CAP     = 512
    POLL_INTERVAL = 5.seconds

    # A tick also stops taking callbacks once their raw sides pass this: they are filed in one
    # commit, and a provider may hand over megabytes with each.
    DRAIN_BYTES = 4 * 1024 * 1024

    # How long a refused write rests before the callbacks it owes are tried again: twice as long
    # after each refusal, up to the maximum. An attempt on a locked database holds every fiber
    # for SQLite's busy timeout, the proxy's included (P6).
    SAVE_RETRY     = 5.seconds
    SAVE_RETRY_MAX = 60.seconds

    # How long leaving the project waits for a poll already out, when what it brings back would
    # be gone from the server (`Provider#hands_over_once?`).
    STOP_GRACE = 1.second

    # How often a live listener re-stamps its session's `last_poll_at` — the cross-process liveness
    # signal the probe OOB minter reads (Oast::StoreMinter). Coarser than POLL_INTERVAL on purpose:
    # it only needs to keep a live session ranked above a stopped one, not to be precise, and a
    # live-but-idle listener draws no callbacks, so this heartbeat is the ONLY thing keeping its row
    # ahead of a newer, stopped session.
    SESSION_HEARTBEAT = 30.seconds

    # Ring cap on the in-memory callback window. A per-project result buffer fed by a NETWORK
    # PEER must have a cap or an eviction policy: unlike every other result list in this layer,
    # growth here is paced by the PROVIDER, not the operator. An interact.sh-class domain
    # attracts unsolicited third-party scanner traffic, and the poller ingests it every
    # POLL_INTERVAL for as long as the listener lives. Unbounded, that is the only buffer in the
    # TUI a third party can grow (Notifications::CAP 100 and Jobs::CAP 50 are bounded; Fuzzer
    # results are operator-triggered and intentionally retain the complete run).
    #
    # This is a VIEW WINDOW, not a destructive trim: every evicted row is still in the
    # `oast_callbacks` table, and `reload` re-forms the window over the newest CALLBACK_CAP of
    # them. 2000 is two orders of magnitude past the few dozen callbacks a real assessment
    # produces, so the operator's own evidence never reaches it; only a flood does.
    CALLBACK_CAP = 2000

    # A live listening session: the engine Session + its provider + poll fiber.
    # `provider_key` is the scope-qualified Oast::ProviderConfig#key (stable across both
    # scopes; a global provider has no project-DB row id to key off).
    class Listener
      getter session : Oast::Session
      getter provider : Oast::Provider
      getter provider_key : String
      getter provider_label : String
      property poller : Oast::Poller?
      property job_id : Int32 = 0

      def initialize(@session, @provider, @provider_key, @provider_label)
      end

      def active? : Bool
        (p = @poller) ? p.running? : false
      end

      # Running AND its last poll reached the provider. `active?` alone is "a fiber is looping",
      # which a listener whose endpoint refuses every poll satisfies forever — see
      # `Oast::Poller#answering?` for what reads this apart.
      def answering? : Bool
        (p = @poller) ? (p.running? && p.answering?) : false
      end
    end

    # A displayed callback row. `id` is its row in the project DB, 0 while that write is still
    # owed (`@unsaved`). The raw sides stay in the table — each is as large as whoever reached
    # the listener chose — and are read for the one row that is opened or filed (`callback_raw`).
    record CbRow, id : Int64, session_id : Int64, uid : String, protocol : String, method : String?,
      source : String?, destination : String, provider : String, at : Time do
      def key : {Int64, String}
        {session_id, uid}
      end
    end

    # The "Add issue" prefill for one callback (see callback_issue_draft). A record rather
    # than three loose returns because the Runner opens the form with it verbatim, and
    # because `host` being NIL is a decision worth naming: an OAST interaction has a source
    # (whoever called back) and a destination (our own listener), and NEITHER is the target
    # host every other issue's `host` column means. Filing the source IP there would poison
    # the Issues tab's `host:` filter with a second meaning; it goes in the title and the
    # evidence instead, where it cannot be mistaken for one.
    record IssueDraft, title : String, host : String?, notes : String

    # How much of each raw side rides into the issue notes. A callback is evidence and the
    # notes column is where it belongs, but `raw_request` is attacker-shaped input from a
    # third-party server — an interactsh domain collects unsolicited scanner traffic — and an
    # issue is exported to Markdown/JSON and read in editors. 8 KiB is far past a DNS query or
    # a blind-SSRF GET, and the untruncated bytes are still in `oast_callbacks`.
    EVIDENCE_CAP = 8192

    # register() outcomes carried back to the main fiber (register is a network call run off
    # the main fiber; persistence + poller start happen here on drain). `db_provider_id` is
    # the project-DB row id to persist on the session (nil for a global-scope provider — it
    # has no row in this project's DB; `provider_config_for` re-resolves those by kind +
    # endpoint instead, so a global provider's sessions still come back named and resumable).
    # `resumed` distinguishes the two round trips this record carries back. A fresh register
    # mints server state and needs an `oast_sessions` row; a RESUME re-arms a session that
    # already has one (`session.id` is its row id, set before the spawn). Inserting again there
    # would fork the callback history: the poller would file the same interactions under a
    # second session id, and the first row — the one holding the payloads the operator planted
    # — would sit at its old hit count forever.
    record RegOk, session : Oast::Session, provider : Oast::Provider, provider_key : String,
      db_provider_id : Int64?, provider_label : String, want_payload : Bool, resumed : Bool = false,
      cancel : Array(Bool) = [false]
    record RegErr, message : String, provider_label : String, provider_key : String,
      cancel : Array(Bool) = [false]
    alias RegResult = RegOk | RegErr

    # A deregister's outcome, carried back from the detached fiber that ran it. `error` is nil
    # when the server let go of the state. It exists because "released" is a claim about a
    # THIRD-PARTY server, not about local state: `gori run oast release` and the MCP
    # `oast_release` both refuse to print it when the deregister failed (the correlation id is
    # still live and its planted payloads still resolve), and the tab was the one surface
    # saying it unconditionally — it fired the request off a fiber and announced success on the
    # next line, before anything had answered.
    # `outcome` rides along because the tab reports a release from `drain_releases`, long after
    # the fiber that performed it is gone — and "released" was never the only success, nor
    # "errored" the only failure. `kind_label` travels with it so the drain can build the one
    # shared sentence (`Oast::Sessions.release_message`) without re-reading the row.
    record ReleaseResult, session_id : Int64, outcome : Oast::Sessions::Release,
      kind_label : String, error : String?

    def initialize(host : Host)
      super(host)
      @providers = [] of Oast::ProviderConfig
      @listeners = [] of Listener
      @callbacks = [] of CbRow
      @max_cb_id = 0_i64                       # every callback row up to this id is folded in (watermark for reconcile)
      @live_ids = Set(Int64).new               # rows past the watermark the live drain has already shown
      @hits = Hash(Int64, Int32).new           # session_id → TOTAL callbacks folded (survives eviction)
      @evicted = 0                             # rows dropped off the old end of the window (still in the DB)
      @evict_announced = false                 # the one-time "the pane is a window now" note has fired
      @session_label = Hash(Int64, String).new # session_id → provider label for the table
      # Callbacks the project DB refused, by {session_id, uid}: shown, held whole, tried again.
      @unsaved = {} of {Int64, String} => Store::OastCallbackRecord
      @save_again_at = nil.as(Time::Instant?) # no write before this, once one was refused
      @save_rest = SAVE_RETRY.as(Time::Span)
      @parting = [] of Oast::Poller # stopped with a poll out that hands its callbacks over once
      @active_sub = 0
      @cb_sel = 0
      @cb_scroll = 0
      @cb_detail = false
      # The callback detail's caret, selection, scroll and draw. This pane holds the raw callback
      # — the evidence an OAST finding rests on — and had no caret and no copy of its own: the
      # tab's `y` copies the PAYLOAD, not what came back.
      # Soft wrap: a callback's body / headers are the payload under inspection, and an
      # interaction record is mostly long single lines.
      @cb_pane = ReadPane.new(wrap: true)
      @cb_pane_key = nil.as({Int64, String}?) # the callback whose text @cb_pane holds
      @filter = TextField.new                 # Callbacks free-text filter (`/`)
      @filter_editing = false
      @prov_sel = 0
      @prov_scroll = 0
      @payload_pick = 0
      @last_payload = nil.as(String?)
      @oast_events = Channel(Oast::Event).new(256)
      @reg_events = Channel(RegResult).new(16)
      @release_events = Channel(ReleaseResult).new(8)
      # Provider key → cancel cell of its register/resume round trip in flight (dedup g/^R). ^X
      # and `stop_all` set the cell; the fiber and `apply_registration` both honour it.
      @registering = {} of String => Array(Bool)
      @deaf = Set(Int64).new                # sessions already announced as not reaching their provider
      @poll_error = Hash(Int64, String).new # session_id → the last poll failure's own sentence
      @cb_version = 0                       # bumped on any @callbacks mutation → invalidates the view caches
      @ordered_cache = nil.as(Array(CbRow)?)
      @ordered_cache_key = nil.as({Int32, String, Int32}?)
      @filtered_cache = nil.as(Array(CbRow)?)
      @filtered_cache_key = nil.as({Int32, String, Int32}?)
      @col_need = nil.as({Int32, Int32}?)    # widest {destination, provider} in @ordered_cache
      @last_session_heartbeat = Time.instant # gate for the last_poll_at heartbeat (see SESSION_HEARTBEAT)
      reload
    end

    # --- identity ---
    def tab : Symbol
      :oast
    end

    # The focus area the space menu shows alongside COMMON: `:detail` with a callback open,
    # `:list` on the callbacks list, `:common` on Providers. The split exists because the two
    # views spend `y` differently — the list copies the payload gori generated, the detail copies
    # what came back — and two sections never render together.
    def command_section : Symbol
      return :common unless callbacks_sub?
      @cb_detail ? :detail : :list
    end

    def command_scope : Verb::Scope
      callbacks_sub? ? Verb::Scope::OastCallbacks : Verb::Scope::OastProviders
    end

    def callbacks_sub? : Bool
      @active_sub == 0
    end

    # --- sub-tab strip (fixed 2: no create/close) ---
    def subtab_labels : Array(String)?
      SUBS
    end

    def subtab_index : Int32
      @active_sub
    end

    def subtabs_fixed? : Bool
      true
    end

    def move_subtab(dir : Int32) : Nil
      set_sub(@active_sub + dir)
    end

    def jump_subtab(idx : Int32) : Nil
      set_sub(idx)
    end

    private def set_sub(idx : Int32) : Nil
      idx = idx.clamp(0, SUBS.size - 1)
      return if idx == @active_sub
      close_detail
      @active_sub = idx
    end

    def body_badge : Symbol
      @filter_editing ? :editor : :body # :editor while the filter bar captures keystrokes
    end

    # Live IME composition flows to the filter bar while it is being edited.
    def set_preedit(text : String) : Bool
      return false unless @filter_editing
      @filter.set_preedit(text)
      true
    end

    def shortcut_hints(menu : HintRow::Menu? = nil) : HintRow
      row = HintRow.new(@host.session.registry, menu: menu)
      if !callbacks_sub?
        row.arrows("Select") if selected_provider
        row.verb("oast.add-provider", "Add")
        if selected_provider
          row.enter("Edit")
          row.verb("oast.toggle-provider", "On/off")
          row.verb("oast.delete-provider", "Delete", :secondary)
        end
        row.menu_exit("Strip")
      elsif @cb_detail
        row.arrows("Move")
        row.add("Shift+Arrows", "Select", :secondary, compact: "⇧←→")
        row.verb("oast.copy-callback", "Copy")
        row.verb("oast.select-line", "Line", :secondary)
        row.menu_exit("Back")
      elsif @filter_editing
        return HintRow.input("Keep", "Clear")
      else
        row.arrows("Select") if selected_callback
        row.verb("oast.listen", "Listen")
        row.verb("oast.generate", "Payload")
        row.arrows("Provider", horizontal: true)
        row.add("y", "Copy", :secondary) if @last_payload
        row.verb("oast.filter", "Filter")
        row.verb("oast.stop", "Stop") if has_active_listener?
        row.enter("Detail") if selected_callback
        row.menu_exit("Strip")
      end
      row
    end

    # --- data ---
    # Authoritative full rebuild (init + on_enter): re-read providers/sessions, then the newest
    # CALLBACK_CAP callbacks (id order == chronological, so no sort). Also reflects any
    # peer-process deletions. Live/soft-sync updates go through reconcile. The eviction counter
    # is recomputed from the table rather than carried across — the window is a function of the
    # table, so a revisit must not inflate it. What the table does not hold yet stays shown.
    def reload : Nil
      store = @host.session.store
      sel_key = selected_callback.try(&.key) # see drain_events
      @providers = Oast.provider_configs(store)
      @callbacks.clear
      @live_ids.clear
      @hits.clear
      @session_label.clear
      store.oast_sessions.each do |s|
        @session_label[s.id] = provider_label_for(s)
      end
      rows = store.oast_callback_rows(0_i64, CALLBACK_CAP)
      @max_cb_id = rows.last?.try(&.id) || 0_i64
      rows.each do |cb|
        @unsaved.delete({cb.session_id, cb.provider_uid})
        show_callback(cb_row(cb))
      end
      # A window that came back short IS the table; only a full one has rows behind it to count.
      if rows.size == CALLBACK_CAP
        @hits = store.oast_callback_counts(@max_cb_id)
        @evicted = @hits.sum { |_, n| n } - rows.size
      else
        @evicted = 0
      end
      @unsaved.each_value { |cb| show_callback(cb_row(cb)) }
      trim_callbacks
      @cb_version += 1
      reanchor_callback_selection(sel_key) if sel_key
      clamp_selection
    end

    # Soft-sync on an external DB change (own commits OR a peer process): refresh the cheap
    # config (providers/sessions/labels), then fold in ONLY callbacks past the watermark. This
    # runs on every data_version bump — up to ~1.3×/sec during capture, even off-tab — so it
    # must stay incremental; the full-table reload lives in reload (init + on_enter).
    def reconcile : Nil
      store = @host.session.store
      rows = store.oast_callback_rows(@max_cb_id, CALLBACK_CAP)
      return reload if rows.size == CALLBACK_CAP # a whole window arrived: more may lie behind it
      @providers = Oast.provider_configs(store)
      store.oast_sessions.each do |s|
        @session_label[s.id] = provider_label_for(s)
      end
      sel_key = selected_callback.try(&.key) # a peer's inserts shift it; see drain_events
      inserted = false
      rows.each { |cb| inserted = true if fold_callback(cb) }
      if last = rows.last?
        @max_cb_id = {@max_cb_id, last.id}.max
        @live_ids.reject! { |id| id <= @max_cb_id }
      end
      trim_callbacks
      @cb_version += 1 if inserted
      reanchor_callback_selection(sel_key) if inserted && sel_key
      clamp_selection
    end

    # Add one persisted callback past the watermark to the in-memory view. Returns true if it
    # was new here: the live drain may have shown it already.
    private def fold_callback(cb : Store::OastCallbackRow) : Bool
      key = {cb.session_id, cb.provider_uid}
      return settle_unsaved(key, cb.id) if @unsaved.has_key?(key)
      return false unless claim_id?(cb.id)
      show_callback(cb_row(cb))
      true
    end

    # Whether row `id` has still to be shown, noting that it now is. The table is what dedups a
    # callback (UNIQUE(session_id, provider_uid)), so its id answers for the pane too: up to the
    # watermark every row was folded in, evicted ones included, and past it are only the few the
    # live drain filed before `reconcile` read them back. Ids are handed out in commit order.
    private def claim_id?(id : Int64) : Bool
      return false if id <= @max_cb_id || !@live_ids.add?(id)
      while @live_ids.delete(@max_cb_id + 1)
        @max_cb_id += 1
      end
      true
    end

    private def show_callback(row : CbRow) : Nil
      @hits[row.session_id] = callbacks_for(row.session_id) + 1
      @callbacks << row
    end

    # Hold @callbacks to CALLBACK_CAP by dropping its OLDEST rows. Every caller appends in
    # arrival order, so the surviving window is the newest CALLBACK_CAP rows, not an arbitrary
    # slice.
    #
    # @cb_sel indexes the REVERSED (newest-first) display, so dropping the old end leaves every
    # newer row's index untouched — the least disruptive end to evict. The one case it moves
    # under is a selection parked at the very bottom of a FULL window during a flood:
    # reanchor_callback_selection cannot find the evicted row and the render clamp lands @cb_sel
    # on its neighbour. Accepted rather than given machinery — that row is leaving either way.
    private def trim_callbacks : Nil
      over = @callbacks.size - CALLBACK_CAP
      return if over <= 0
      @callbacks.shift(over)
      @evicted += over
    end

    def on_enter : Nil
      reload
    end

    # The name a session's rows are labelled with. Routes through `provider_config_for`, so a
    # session registered against a GLOBAL provider — which has no project-DB row id to key off,
    # and so used to fall back to the bare kind label after every restart — comes back named.
    # Only a provider that is genuinely gone reaches the fallback now.
    private def provider_label_for(s : Store::OastSessionRecord) : String
      if p = provider_config_for(s)
        p.name
      else
        Oast::ProviderKind.parse?(s.kind).try(&.label) || s.kind
      end
    end

    private def cb_row(cb : Store::OastCallbackRow | Store::OastCallbackRecord) : CbRow
      CbRow.new(cb.id, cb.session_id, cb.provider_uid, cb.protocol, cb.method, cb.source_ip,
        cb.full_id, @session_label[cb.session_id]? || "oast", LocalTime.instant(cb.created_at))
    end

    # The two raw sides of one callback, or nil when the project DB could not be read.
    private def callback_raw(row : CbRow) : {String, String?}?
      raw = if cb = @unsaved[row.key]?
              {cb.raw_request, cb.raw_response}
            else
              @host.session.store.oast_callback_raw(row.id)
            end
      raw.try { |(req, resp)| {String.new(req), resp.try { |b| String.new(b) }} }
    rescue ex : DB::Error | SQLite3::Exception
      ::Log.warn(exception: ex) { "oast callback #{row.id} could not be read" }
      nil
    end

    # --- enabled providers (payload bar picks among these) ---
    private def enabled_providers : Array(Oast::ProviderConfig)
      @providers.select(&.enabled)
    end

    private def picked_provider : Oast::ProviderConfig?
      ep = enabled_providers
      return nil if ep.empty? || @payload_pick == 0
      ep[(@payload_pick - 1).clamp(0, ep.size - 1)]?
    end

    # =========================================================================
    # The "All" position → one provider
    # =========================================================================
    #
    # The payload bar has an All position, which is legible for the CALLBACKS table (show every
    # provider's hits) and meaningless for `g` / `^R` / `^X`, each of which acts on exactly one
    # provider. All three used to answer that with a status line — "select a specific provider
    # (use ‹/› to cycle)" — which is a refusal that names a second, invisible step: the operator
    # pressed a key, was told no, and had to go find a bar they were not looking at.
    #
    # Two thirds of that is answerable without asking. With NO enabled provider the answer is
    # "add one", not "pick one". With exactly ONE, All *is* that provider, so the pick is
    # busywork — resolve it in place and let the bar show what happened. Only a genuine
    # ambiguity (two or more enabled, bar on All) is a question, and `g`/`^R` ask it as a card
    # at their open-site (see Runner#oast_generate) rather than as a refusal.

    # An action needing one provider has more than one candidate — the open-site's cue to open
    # OastProviderPicker instead of calling the action straight through.
    def provider_pick_needed? : Bool
      @payload_pick == 0 && enabled_providers.size > 1
    end

    # The enabled providers as picker rows, in the Providers sub-tab's order.
    def provider_pick_rows : Array(OastProviderPicker::Row)
      enabled_providers.map do |p|
        OastProviderPicker::Row.new(
          key: p.key,
          name: p.name,
          kind: Oast::ProviderKind.parse?(p.kind).try(&.label) || p.kind,
          host: p.host,
          scope: p.global? ? "global" : "project",
          live: !listener_for(p.key).nil?)
      end
    end

    # Point the payload bar at the provider the card committed. Addressed BY KEY, never by the
    # card's row index: the enabled list is re-formed on every reload/soft-sync — a peer process
    # toggling a provider is enough — so an index captured when the card opened can name a
    # different provider by the time ↵ lands. false when it is gone (the caller must not act).
    def select_provider(key : String) : Bool
      idx = enabled_providers.index { |p| p.key == key }
      unless idx
        @host.status("that provider is gone or was disabled — pick another")
        return false
      end
      @payload_pick = idx + 1
      # The pick also NARROWS the callbacks table (filtered_callbacks keys off @payload_pick),
      # so the row cursor can now sit past the end of a shorter list — the same reason
      # cycle_provider clamps. Unclamped, the table draws no highlighted row and ↵ / ⇧F go inert
      # until the operator happens to press an arrow key.
      clamp_selection
      true
    end

    # Both answer whether the pick RESOLVED, which is what the picker card's on_commit returns:
    # a key that no longer names an enabled provider must leave the card up, with something left
    # to pick, rather than close it onto a status line the operator can no longer act on.
    def generate_payload_with(key : String) : Bool
      return false unless select_provider(key)
      generate_payload
      true
    end

    def start_listening_with(key : String) : Bool
      return false unless select_provider(key)
      start_listening_action
      true
    end

    # Collapse the All position onto the only enabled provider there is. A no-op when there are
    # none (nothing to resolve) or several (an operator question — see provider_pick_needed?).
    private def resolve_single_provider : Nil
      return unless @payload_pick == 0 && enabled_providers.size == 1
      @payload_pick = 1
      clamp_selection # narrows the table, exactly as select_provider does
    end

    # Why an action found no provider to run against. Nothing enabled is a different problem
    # from an unresolved All, and telling an operator with no providers to "pick one" sends
    # them to a bar that has nothing on it.
    private def no_provider_status(action : String) : String
      return "no enabled provider — add one in the Providers tab" if enabled_providers.empty?
      "pick a provider to #{action} — ←/→ on the bar"
    end

    # =========================================================================
    # Actions (also reachable as verbs / space menu)
    # =========================================================================

    # Get an OAST payload for the picked provider: generate locally if a listener already
    # exists, else start listening (register off-fiber) and deliver the payload when ready.
    def generate_payload : Nil
      resolve_single_provider
      prov = picked_provider
      return @host.status(no_provider_status("generate a payload")) unless prov
      if listener = listener_for(prov.key)
        url = listener.provider.generate_payload(listener.session)
        deliver_payload(url)
      else
        start_listening(prov, want_payload: true)
      end
    end

    def copy_payload : Nil
      if url = @last_payload
        Clipboard.copy(url)
        @host.status("copied OAST payload")
      else
        @host.status("no payload yet — press g to generate")
      end
    end

    def start_listening_action : Nil
      resolve_single_provider
      prov = picked_provider
      return @host.status(no_provider_status("listen")) unless prov
      if listener_for(prov.key)
        @host.status("already listening with #{prov.name}")
      else
        start_listening(prov, want_payload: false)
      end
    end

    # `^X` keeps the bar as its selector — its rows would be the LIVE listeners, not the enabled
    # providers, and an All that meant "stop everything" is a behaviour change, not a prompt.
    # It still gets the single-provider collapse, so the one-provider project never sees a
    # "select a provider" that has only one answer.
    def stop_listening : Nil
      resolve_single_provider
      prov = picked_provider
      return @host.status(no_provider_status("stop listening")) unless prov
      listener = listener_for(prov.key)
      unless listener
        # A register still in flight would otherwise start listening a moment after this said no.
        if cancel = @registering.delete(prov.key)
          cancel[0] = true
          return @host.status("cancelled registering with #{prov.name}")
        end
        return @host.status("not listening with #{prov.name}")
      end
      stop_listener(listener)
      @host.status("stopped listening with #{prov.name} — session kept, resume it with #{shortcut_label("oast.sessions")}")
    end

    # Stop every live listener on a project-level exit (leave project / quit). A listener
    # is an `:oast` job like any other, so it answers `Jobs#any_active?` and is named in the
    # leave confirm — leaving it polling a third-party provider from a project the operator
    # believes they closed is the same defect as a crawl that keeps sending. Reuses
    # stop_listener, so quitting keeps the sessions resumable exactly as an explicit stop does.
    # Iterates a COPY: stop_listener deletes from @listeners.
    def stop_all : Nil
      # Cancel the round trips still in flight first: their results land after the drain is
      # gone, so the fiber releases a fresh registration itself. One already queued is
      # drained here, and `apply_registration` discards it the same way.
      @registering.each_value { |c| c[0] = true }
      @registering.clear
      drain_registrations
      @listeners.dup.each { |l| stop_listener(l) }
      file_last_callbacks
    end

    # The project DB closes next, so whatever the pollers hold has to reach it now. The channel
    # is closed behind them: a poller with more to say must end, not wait on a drain that is gone.
    private def file_last_callbacks : Nil
      give_up = Time.instant + STOP_GRACE
      while @parting.any?(&.busy?) && Time.instant < give_up
        take_events
        sleep 10.milliseconds
      end
      while take_events
      end
      @oast_events.close
      @save_again_at = nil
      until @unsaved.empty?
        retry_unsaved
        break if @save_again_at
      end
      return if @unsaved.empty?
      ::Log.warn { "#{Gori.plural(@unsaved.size, "OAST callback")} could not be saved to the project DB before it closed" }
    end

    private def start_listening(prov : Oast::ProviderConfig, want_payload : Bool) : Nil
      # A register round-trip takes a few seconds and only appends the Listener on the
      # drain tick AFTER it returns, so listener_for is nil the whole time. Without an
      # in-flight guard a second g/^R spawns a duplicate register → two sessions, two
      # Listeners and two poller fibers for one provider. Dedup on the provider key.
      key = prov.key
      return @host.status("already registering with #{prov.name}…") if @registering.has_key?(key)
      kind = Oast::ProviderKind.parse?(prov.kind)
      return @host.status("unknown provider type #{prov.kind}") unless kind
      provider = Oast::Provider.build(kind, prov.host, prov.token)
      http = Oast::HttpClient.new
      reg = @reg_events
      label = prov.name
      db_id = prov.project_id
      @registering[key] = cancel = [false]
      spawn(name: "gori-oast-register") do
        session = provider.register(http)
        # Cancelled while in flight (^X, or the project closed — no drain is left to hear it):
        # nothing kept this registration, so release it here rather than leak it on the server.
        next Oast::Sessions.release_detail(provider, session, http) if cancel[0]
        reg.send(RegOk.new(session, provider, key, db_id, label, want_payload, cancel: cancel))
      rescue ex
        reg.send(RegErr.new(ex.message || "register failed", label, key, cancel: cancel))
      end
      @host.status("registering with #{label}…")
    end

    # =========================================================================
    # Persisted sessions (resume / release)
    # =========================================================================

    # Every persisted session of this project, newest first, as the resume picker's rows.
    # Newest first because a session list is read as a stack: the one you were just using is
    # the one you want back.
    def session_rows : Array(OastSessionPicker::Row)
      live = @listeners.select(&.active?).map(&.session.id).to_set
      @host.session.store.oast_sessions.reverse.map do |s|
        OastSessionPicker::Row.new(
          session_id: s.id,
          provider: @session_label[s.id]? || provider_label_for(s),
          payload_host: payload_host_for(s),
          started_at: LocalTime.instant(s.created_at),
          hits: callbacks_for(s.id),
          live: live.includes?(s.id))
      end
    end

    # Re-arm a persisted session and start polling it again. The network half (`resume`) runs
    # off the main fiber and lands back through the SAME @reg_events channel a fresh register
    # uses, so a resume and a register can never race into two listeners for one provider.
    def resume_session(session_id : Int64) : Nil
      rec = @host.session.store.get_oast_session(session_id)
      return @host.status("session ##{session_id} is gone") unless rec
      return @host.status("already listening on session ##{session_id}") if @listeners.any? { |l| l.active? && l.session.id == session_id }
      kind = Oast::ProviderKind.parse?(rec.kind)
      return @host.status("session ##{session_id} names an unknown provider type #{rec.kind}") unless kind

      # A listener is addressed BY ITS PROVIDER everywhere else in this tab — ^X, `g` and the
      # payload picker all resolve through `listener_for(picked_provider.key)` — so a resumed
      # session must land under a provider key or it would be a poller the operator could see
      # and never stop.
      return unless config = resume_config(rec, session_id)
      key = config.key
      return @host.status("already registering with #{config.name}…") if @registering.has_key?(key)
      # ONE listener per provider key, the invariant `listener_for` rests on. Resuming a second
      # session of a provider that is already listening would put two Listeners under one key,
      # and every lookup after that — stop, generate, the job note — would silently pick one.
      if listener_for(key)
        return @host.status("already listening with #{config.name} — stop it first (#{shortcut_label("oast.stop")})")
      end

      session = session_from_record(rec)
      # The HOST comes from the session, never from the provider config: the session's secrets
      # only mean anything to the server that minted them, and a provider whose host was edited
      # since would send this correlation id somewhere that has never heard of it. The TOKEN
      # does prefer the config — it is a credential, and a rotated one is the live one.
      provider = Oast::Provider.build(kind, rec.server_url, config.token || rec.token)
      label = config.name
      http = poll_http
      reg = @reg_events
      db_id = config.project_id
      @registering[key] = cancel = [false]
      spawn(name: "gori-oast-resume") do
        provider.resume(http, session)
        # Cancelled, it lands and is dropped (`settle_in_flight`): the session keeps its row.
        reg.send(RegOk.new(session, provider, key, db_id, label, false, resumed: true, cancel: cancel))
      rescue ex
        reg.send(RegErr.new(ex.message || "resume failed", label, key, cancel: cancel))
      end
      @host.status("resuming #{label} session ##{session_id}…")
    end

    # The provider a resume files its listener under, or nil with the reason said: ambiguous,
    # gone, or disabled.
    private def resume_config(rec : Store::OastSessionRecord, session_id : Int64) : Oast::ProviderConfig?
      config = Oast::Sessions.resolve(rec, @providers)
      if config.is_a?(Oast::Sessions::Ambiguous)
        # Filing it under one of them would poll with that provider's token (#1192). Headless
        # `gori run oast resume` binds no provider and polls with the session's own token.
        return @host.status("#{Oast::Sessions.ambiguous_message(config, session_id)} — " \
                            "resume it with `gori run oast resume #{session_id}`")
      end
      unless config
        return @host.status("session ##{session_id}'s provider is gone — re-add #{rec.kind} #{rec.server_url} in Providers to resume it")
      end
      # A disabled provider leaves every picker, so its listener could never be stopped; the
      # round trip would only land to be discarded (`apply_registration`).
      return @host.status("#{config.name} is disabled — enable it in Providers to resume ##{session_id}") unless config.enabled
      config
    end

    # Deregister a session's server-side state, stopping its poller first if it is live. The
    # local row and every callback it collected stay — this releases the LISTENER, not the
    # evidence, and an operator who wanted the findings gone would say so on the Issues tab.
    def release_session(session_id : Int64) : Nil
      rec = @host.session.store.get_oast_session(session_id)
      return @host.status("session ##{session_id} is gone") unless rec
      if listener = @listeners.find { |l| l.session.id == session_id }
        stop_listener(listener, release: true)
      else
        kind = Oast::ProviderKind.parse?(rec.kind)
        return @host.status("session ##{session_id} names an unknown provider type #{rec.kind}") unless kind
        config = provider_config_for(rec)
        deregister(Oast::Provider.build(kind, rec.server_url, config.try(&.token) || rec.token),
          session_from_record(rec), report: true)
      end
      # NOT "released" — the deregister is a network round trip that has not happened yet.
      # `drain_releases` says which of the two it turned out to be.
      @host.status("releasing session ##{session_id}…")
    end

    # Rebuild the engine Session from its row, and re-resolve the provider it belongs to.
    # Both live in `Oast::Sessions` — the surface-free half of this controller — because
    # `gori run oast` and the MCP oast_* tools resume the same rows and must rebuild them
    # identically (a session whose secrets or endpoint were reconstructed differently on one
    # surface would poll a correlation id the server has never heard of).
    private def session_from_record(rec : Store::OastSessionRecord) : Oast::Session
      Oast::Sessions.session_from_record(rec)
    end

    private def provider_config_for(rec : Store::OastSessionRecord) : Oast::ProviderConfig?
      Oast::Sessions.config_for(rec, @providers)
    end

    # What the operator recognises a session BY: the host its payloads point at. That is the
    # session's own server_url host for every provider whose payload is a URL, and the
    # interactsh server host for the one whose payload is a bare DNS name — which is what
    # `Session#host` already computes, so build one and ask it.
    private def payload_host_for(rec : Store::OastSessionRecord) : String
      session_from_record(rec).host
    end

    private def listener_for(provider_key : String?) : Listener?
      return nil unless provider_key
      @listeners.find { |l| l.provider_key == provider_key && l.active? }
    end

    # Stop polling. `release` is what separates "I'm done watching for now" from "I'm done
    # with this engagement".
    #
    # It defaults to FALSE, and that default is the whole resume feature. Stopping used to
    # deregister unconditionally, which for interactsh tells the server to forget the
    # correlation id — so every payload already planted stopped resolving the moment the
    # operator pressed ^X, and quitting gori (stop_all) did the same to every session at once.
    # For the one workbench whose findings arrive HOURS after the request that caused them,
    # that turned a normal exit into evidence destruction. Now the server state outlives the
    # poll fiber, and `resume_session` picks it back up.
    #
    # Release stays reachable — it is the honest counterpart, and leaving state on a public
    # third-party interaction server after an engagement is its own hygiene problem — but it
    # is now something the operator ASKS for, from the resume picker's `x`.
    private def stop_listener(listener : Listener, release : Bool = false) : Nil
      if poller = listener.poller
        poller.stop
        @parting.select!(&.busy?)
        @parting << poller if poller.busy? && listener.provider.hands_over_once?
      end
      @host.jobs.finish(listener.job_id, :stopped, "stopped") if listener.job_id != 0
      deregister(listener.provider, listener.session, report: true) if release
      @listeners.delete(listener)
    end

    # Release server-side state, off the main fiber. This runs detached, so an exception here
    # has no one to report to — hence the rescue — but `Provider#deregister` does raise in
    # practice (interactsh refuses a status outside its accepted set), and swallowing that
    # silently is what let the tab claim a release it never got.
    #
    # `report` is false for the ONE caller that is not an operator's release: the discard path
    # in `apply_registration`, tearing down a fresh registration whose provider row vanished
    # mid-flight. That session has no row — its id is still 0 — so a "released session #0"
    # would name nothing the operator ever saw.
    private def deregister(provider : Oast::Provider, session : Oast::Session,
                           report : Bool = false) : Nil
      http = poll_http
      ch = @release_events
      sid = session.id
      label = session.kind.label
      # `release_detail` owns the four-way answer — including "this backend has no teardown",
      # which is what the tab used to print as "released". Calling it rather than re-deciding
      # keeps the three surfaces on one verdict; it is the same reason the drain builds its
      # sentence with `release_message`. It never raises, so the fiber cannot die silently.
      spawn(name: "gori-oast-deregister") do
        outcome, err = Oast::Sessions.release_detail(provider, session, http)
        ch.send(ReleaseResult.new(sid, outcome, label, err)) if report
      rescue ex
        # `release_detail` never raises (it owns the four-way answer), so what is left is the
        # SEND — the drain is gone with the project and the channel closed under a release the
        # operator has already been told is in flight. An unrescued raise in `spawn` prints its
        # backtrace to STDERR, which under the TUI is the alternate screen (#411), so the one
        # visible sign of a detached teardown failing would be a garbled display.
        ::Log.error(exception: ex) { "oast deregister fiber died" }
      end
    end

    private def deliver_payload(url : String) : Nil
      @last_payload = url
      Clipboard.copy(url)
      @host.status("OAST payload ready + copied: #{url}")
    end

    # Cross-tab: a listener exists → a payload can be generated locally (no network).
    def has_active_listener? : Bool
      @listeners.any?(&.active?)
    end

    # Cross-tab: generate a fresh payload from a live listener (LOCAL, no network). nil when
    # there is none (the caller toasts a hint).
    #
    # The PICKED provider wins over "the first one running". The payload bar is the tab's
    # selector for every other action — `g`, ^R, ^X and the callbacks table all key off it — so
    # an operator who pointed it at their private interactsh and then pressed `O` in Repeater
    # had every right to expect that provider's payload, and instead got whichever listener
    # happened to sit first in @listeners. The bar's All position names no provider, so it
    # falls through to the first active listener, which is what this always did.
    def generate_for_insert : String?
      listener = listener_for(picked_provider.try(&.key)) || @listeners.find(&.active?)
      return nil unless listener
      url = listener.provider.generate_payload(listener.session)
      @last_payload = url
      url
    end

    # =========================================================================
    # Providers management
    # =========================================================================

    def open_add_provider : Nil
      @host.open_oast_provider_editor(nil)
    end

    def open_edit_provider : Nil
      return @host.status("no provider selected") unless p = selected_provider
      @host.open_oast_provider_editor(p)
    end

    def toggle_provider : Nil
      return unless p = selected_provider
      on = !p.enabled
      ok = p.global? ? Settings.set_oast_provider_enabled(p.id, on) : @host.session.store.set_oast_provider_enabled(p.project_id.not_nil!, on)
      # A disabled provider leaves every picker, so its listener could never be stopped again
      # (mirrors delete_provider). Not released: ⇧R can still resume the session.
      if ok && !on && (l = @listeners.find { |ls| ls.provider_key == p.key })
        stop_listener(l)
      end
      @host.status("provider #{p.name} NOT #{on ? "enabled" : "disabled"} — #{not_saved(p.global?)}") unless ok
      reload
    end

    def delete_provider : Nil
      return unless p = selected_provider
      @host.confirm("DELETE PROVIDER", "Delete OAST provider “#{p.name}”?\nIts callback history is kept.",
        confirm_label: "delete", danger: true) do
        ok = p.global? ? Settings.delete_oast_provider(p.id) : @host.session.store.delete_oast_provider(p.project_id.not_nil!)
        # Only once the provider is really gone: a refused delete leaves it, listener and all.
        if ok && (l = @listeners.find { |ls| ls.provider_key == p.key })
          stop_listener(l)
        end
        @host.status("provider #{p.name} NOT deleted — #{not_saved(p.global?)}") unless ok
        reload
      end
    end

    # Called back by the runner when the provider overlay commits. Returns false (keep the
    # form open) when invalid. A scope change on edit moves the provider between the global
    # library and the project DB (mirrors ProbeController#apply_custom_rule) — its prior
    # enabled state is carried over (not reset to on), and any listener still keyed to the
    # OLD scope/id is stopped first (mirrors delete_provider), since the move mints a fresh
    # key that nothing could ever reach it under again otherwise.
    #
    # A write that did not land keeps the form open with the reason, so what was typed is not
    # lost under a success toast. A MOVE inserts into the new scope first and deletes from the
    # old one only once that insert committed: the other order lost the provider outright when
    # the second write was refused.
    def save_provider(ov : OastProviderOverlay) : Bool
      if err = ov.host_error
        @host.status("provider: #{err}")
        return false
      end
      return false unless ov.valid?
      store = @host.session.store
      if id = ov.edit_id
        return false unless edit_provider(store, ov, id)
      else
        return provider_not_saved(ov, "added", ov.scope == "global") unless insert_provider(store, ov, true)
        @host.status("added provider #{ov.provider_name}")
      end
      reload
      true
    end

    # The edit half of `save_provider`: false keeps the form open (the reason is already on the
    # status line). A provider copied into its new scope whose old copy could not be removed is
    # NOT a failure to retry — the form closes and the line says what is left behind.
    private def edit_provider(store : Store, ov : OastProviderOverlay, id : String) : Bool
      old = @providers.find { |p| p.scope == ov.edit_scope && p.id == id }
      prev_enabled = old.try(&.enabled)
      prev_enabled = true if prev_enabled.nil?
      if ov.scope == ov.edit_scope
        ok = if ov.scope == "global"
               Settings.update_oast_provider(id, ov.provider_name, ov.kind.label, ov.host, ov.token)
             else
               store.update_oast_provider(id.to_i64, ov.provider_name, ov.kind.label, ov.host, ov.token, prev_enabled)
             end
        return provider_not_saved(ov, "updated", ov.scope == "global") unless ok
      else
        return provider_not_saved(ov, "moved", ov.scope == "global") unless insert_provider(store, ov, prev_enabled)
        if old && (l = @listeners.find { |ls| ls.provider_key == old.key })
          stop_listener(l)
        end
        removed = ov.edit_scope == "global" ? Settings.delete_oast_provider(id) : store.delete_oast_provider(id.to_i64)
        unless removed
          @host.status("provider #{ov.provider_name} copied to #{ov.scope}, but the #{ov.edit_scope} " \
                       "copy could NOT be removed — #{not_saved(ov.edit_scope == "global")}")
          return true
        end
      end
      @host.status("updated provider #{ov.provider_name}")
      true
    end

    private def insert_provider(store : Store, ov : OastProviderOverlay, enabled : Bool) : Bool
      if ov.scope == "global"
        !Settings.add_oast_provider(ov.provider_name, ov.kind.label, ov.host, ov.token, enabled).empty?
      else
        project_count = @providers.count { |p| !p.global? }
        store.insert_oast_provider(ov.provider_name, ov.kind.label, ov.host, ov.token, enabled, project_count) != 0
      end
    end

    private def provider_not_saved(ov : OastProviderOverlay, verb : String, global : Bool) : Bool
      @host.status("provider #{ov.provider_name} NOT #{verb} — #{not_saved(global)}")
      false
    end

    private def not_saved(global : Bool) : String
      global ? "could not write #{Settings.path}" : "the project store is busy; try again"
    end

    private def selected_provider : Oast::ProviderConfig?
      @providers[@prov_sel]?
    end

    # =========================================================================
    # Rendering
    # =========================================================================

    # Cards on the canvas, no outer frame (`BodyChrome.framed`).
    def body_shell? : Bool
      false
    end

    def render_body(screen : Screen, rect : Rect, focus : Symbol) : Nil
      subtabs_focused = focus == :subtabs
      body_focused = focus == :body
      @subtab_start = BodyChrome.framed_body(screen, rect, false, subtabs_focused,
        subtab_labels, @active_sub, @subtab_start,
        tab: tab, find: subtab_find_shown?, find_lit: @host.subtab_find_focused?, marked: marked_chip_set, shell: body_shell?) do |content|
        if callbacks_sub?
          render_callbacks(screen, content, body_focused)
        else
          render_providers(screen, content, body_focused)
        end
      end
    end

    private def render_callbacks(screen : Screen, rect : Rect, focused : Bool) : Nil
      return if rect.h < 2
      # payload bar (2 rows)
      bar = Rect.new(rect.x, rect.y, rect.w, 2)
      render_payload_bar(screen, bar)
      body = Rect.new(rect.x, rect.y + 2, rect.w, rect.h - 2)
      if @cb_detail && (row = selected_callback)
        render_callback_detail(screen, body, row, focused)
      elsif table = callbacks_table(rect)
        # Nil on a body the payload bar used up entirely: the table's border meta would
        # still print its count, on the row past the rect. The filter has a row above the
        # table only while it is being typed in; at rest it rides the table's border.
        render_filter_bar(screen, Rect.new(body.x, body.y, body.w, 1)) if table.y > body.y
        render_callback_table(screen, table, focused)
      end
    end

    # The filter bar while it is being typed in: `filter › <input>`, naming the fields until
    # the first keystroke. One row, so the fields ride the empty input rather than a hint row
    # of their own. At rest there is no bar (`Frame.filter_label` on the table's border).
    private def render_filter_bar(screen : Screen, rect : Rect) : Nil
      return if rect.empty?
      screen.fill(Rect.new(rect.x, rect.y, rect.w, 1), Theme.bg)
      prefix = "filter › "
      screen.text(rect.x + 1, rect.y, prefix, Theme.accent, Theme.bg)
      base = rect.x + 1 + prefix.size
      screen.input_line(base, rect.y, @filter.value, @filter.caret, @filter.preedit,
        Theme.text_bright, Theme.bg, width: {rect.w - prefix.size - 2, 0}.max)
      if @filter.value.empty? && @filter.preedit.empty?
        screen.text(base + 2, rect.y, "fields: proto  method  source  dest  provider", Theme.muted, Theme.bg,
          width: {rect.right - 1 - (base + 2), 0}.max)
      end
    end

    # The payload row before a URL has been made. `g` refuses without an ENABLED provider, so
    # the row does not offer it then: it used to, one line above a card saying none exists.
    # "or enable": a provider that is configured and toggled off is the same refusal.
    private def payload_hint(has_provider : Bool) : String
      return keys("press {oast.generate} to get an OAST payload URL (copies to clipboard)") if has_provider
      "no enabled provider — add or enable one on the Providers sub-tab"
    end

    private def render_payload_bar(screen : Screen, rect : Rect) : Nil
      screen.fill(Rect.new(rect.x, rect.y, rect.w, 1), Theme.panel)
      ep = enabled_providers
      x = rect.x + 1
      x = screen.text(x, rect.y, "provider ", Theme.muted, Theme.panel)
      name = if ep.empty?
               "‹ none — add one › "
             elsif @payload_pick == 0
               "‹ All ›"
             else
               prov = ep[@payload_pick - 1]?
               prov ? "‹ #{prov.name} ›" : "‹ unknown ›"
             end
      # A live listener that its provider is REFUSING must not draw the same green dot as one
      # that is collecting. `active?` is only "a fiber is looping", which a listener whose
      # endpoint answers 401 to every poll (a rotated api key, an expired webhook token)
      # satisfies forever — the two states `Provider#poll` raises rather than conflate, and
      # that `Poller#answering?` exists to keep apart. The tab computed the distinction for the
      # `last_poll_at` heartbeat and then showed the operator a steady "●listening" regardless,
      # so the one surface watching the listener was the one that could not see it had stopped
      # being one. The only other signal was an "OAST poll error" status line, which scrolls
      # past on the next status write.
      live = if @payload_pick == 0
               @listeners.select(&.active?)
             else
               one = ep[@payload_pick - 1]?.try { |p| listener_for(p.key) }
               one ? [one] : [] of Listener
             end
      x = screen.text(x, rect.y, name, Theme.accent, Theme.panel)
      unless live.empty?
        if live.any?(&.answering?)
          screen.text(x, rect.y, "  ●listening", Theme.green, Theme.panel)
        else
          screen.text(x, rect.y, "  ●not answering", Theme.yellow, Theme.panel)
        end
      end
      # payload row
      if url = @last_payload
        screen.text(rect.x + 1, rect.y + 1, url, Theme.text_bright, Theme.bg, width: rect.w - 2)
      else
        screen.text(rect.x + 1, rect.y + 1, payload_hint(!ep.empty?), Theme.muted, Theme.bg, width: rect.w - 2)
      end
    end

    # The border run the CALLBACKS card carries instead of a title: the window's count, plus the
    # eviction caveat when there is one. `Frame.border_meta` draws NOTHING when its run will not
    # fit — where the retired card TITLE was merely clipped — so a narrow pane falls back to the
    # bare count. Losing the caveat to width is survivable; losing the number with it would be
    # the silent cap this pane exists to make visible.
    # Returns the x the meta was drawn at, or nil when neither form fit.
    private def draw_callback_meta(screen : Screen, rect : Rect, count : String, capped : String) : Int32?
      Frame.border_meta(screen, rect, "", capped) || Frame.border_meta(screen, rect, "", count)
    end

    # The resting filter on the table's top border, clipped short of the count the meta just
    # drew: the count is what says the pane is a window, so a long query yields to it. No key
    # to name while typing (the bar is up) or with nothing caught to narrow.
    private def draw_callback_filter_label(screen : Screen, rect : Rect, meta_x : Int32?) : Nil
      query = @filter.value.strip
      return if @filter_editing || (@callbacks.empty? && query.empty?)
      Frame.filter_label(screen, Frame.after_title(rect, nil), rect.y, RowFilter.label_limit(rect, meta_x), query, key: {@host.session.registry, "oast.filter"})
    end

    private def render_callback_table(screen : Screen, rect : Rect, focused : Bool) : Nil
      ordered = ordered_callbacks
      filtering = !@filter.value.strip.empty?
      # A capped pane must SAY it is capped. Once the window has evicted, a bare count is the
      # worst of both: `2000` stands still while callbacks keep arriving, reading as "nothing
      # new" in the one tab whose whole job is evidence. Name the window, the total behind it,
      # and where the rest went.
      held = @evicted > 0 ? "#{@callbacks.size} of #{@callbacks.size + @evicted}" : @callbacks.size.to_s
      # No `CALLBACKS` on the border: the sub-tab chip one row above already says it, and the
      # word was printed twice within five rows. What was fused to it — the count and the
      # eviction caveat — is the part that carries information, so it moves to the border meta.
      count = filtering ? "#{ordered.size}/#{held}" : held
      capped = @evicted > 0 ? "#{count} · #{@evicted} older kept in the project DB" : count
      Frame.card(screen, rect, border: focused ? Theme.focus_gold : Theme.border, bg: Theme.bg)
      draw_callback_filter_label(screen, rect, draw_callback_meta(screen, rect, count, capped))
      inner = rect.inset(1, 1)
      if ordered.empty?
        # A FILTERED miss keeps its line. The card explains how the tab works, and an operator
        # who has typed a query already knows — what they need is the query back and the
        # eviction caveat below it, neither of which a card would say.
        unless filtering
          TrafficEmptyState.render(screen, inner, variant: :oast,
            has_provider: !enabled_providers.empty?)
          return
        end
        screen.text(inner.x + 1, inner.y, "no callbacks match “#{@filter.value.strip}” — esc to clear",
          Theme.muted, Theme.bg, width: inner.w - 2)
        # A no-match over a WINDOW is not a no-match over the evidence. Unqualified, the
        # operator filters for the source IP they care about, reads "no match", and concludes
        # it never hit — when the row is sitting in the table the filter never saw. Its OWN row
        # (not appended to the message) so it survives the width clamp on an 80-column terminal,
        # where a tacked-on clause is exactly the part that gets cut.
        if @evicted > 0 && inner.h > 1
          screen.text(inner.x + 1, inner.y + 1,
            "filter covers the newest #{@callbacks.size} only — #{@evicted} older are in the project DB",
            Theme.yellow, Theme.bg, width: inner.w - 2)
        end
        return
      end
      cols = callback_cols(inner, ordered)
      draw_callback_header(screen, inner, cols)
      rows_rect = Rect.new(inner.x, inner.y + 1, inner.w, inner.h - 1)
      visible = rows_rect.h
      return if visible <= 0 # a collapsed pane (tiny terminal) has no rows to draw; a negative slice count would raise
      # Keep the selection in view in BOTH directions (@cb_sel may have moved via keys or
      # the wheel, neither of which advances the viewport downward on its own). `ordered` is
      # the filtered, newest-first projection this loop slices — `callback_row_at` runs the
      # SAME call against the same list so the hit-test inverts this window exactly.
      @cb_scroll = Viewport.scroll_to_show(@cb_sel, @cb_scroll, visible, ordered.size)
      ordered[@cb_scroll, visible]?.try &.each_with_index do |row, i|
        py = rows_rect.y + i
        abs = @cb_scroll + i
        draw_callback_row(screen, rows_rect, py, row, abs == @cb_sel, focused, cols)
      end
    end

    # The header labels are clamped by the SAME geometry the rows use. Unclamped they had
    # `Screen#text`'s default limit — the whole screen — so on a narrow pane DESTINATION ran
    # over the PROVIDER label (`PROVIDERTINATION` at 70 columns) and straight through the
    # card's right border (at 52 and under).
    private def draw_callback_header(screen : Screen, inner : Rect, cols : {Int32, Int32, Int32, Int32}) : Nil
      y = inner.y
      screen.text(inner.x + 2, y, "PROTO", Theme.muted, Theme.bg, width: cell_w(inner, inner.x + 2, 6))
      screen.text(inner.x + 9, y, "METHOD", Theme.muted, Theme.bg, width: cell_w(inner, inner.x + 9, 8))
      screen.text(inner.x + 18, y, "SOURCE", Theme.muted, Theme.bg, width: cell_w(inner, inner.x + 18, 17))
      dest_x, dest_w, time_w, prov_w = cols
      screen.text(dest_x, y, "DESTINATION", Theme.muted, Theme.bg, width: dest_w) if dest_w > 0
      screen.text(dest_x + dest_w + 1, y, "TIME", Theme.muted, Theme.bg, width: time_w) if time_w > 0
      screen.text(inner.right - prov_w, y, "PROVIDER", Theme.muted, Theme.bg, width: prov_w) if prov_w > 0
    end

    # The PROVIDER column's width. It was pinned at 17 columns hard against the right edge, so a
    # provider named after its own domain (`Demo OAST (oast.demo.test)`) truncated to
    # `Demo OAST (oast.…` on a 200-column terminal while a hundred blank columns sat in
    # DESTINATION beside it — the one field with a bounded, known length losing to the one that
    # can be any length.
    #
    # So it takes what the widest provider needs, but only out of the SLACK: DESTINATION is
    # served first, and PROVIDER may grow into what is left over. A share of the pane (a third,
    # say) is the wrong ceiling and was the first thing tried — at 80 columns it handed PROVIDER
    # 24 and squeezed DESTINATION to `a1b2c3d4.o…`, which inverts the priority, since the
    # destination is the evidence and the provider is a label. With no slack this returns the 17
    # it always was, so a narrow pane lays out exactly as it did before.
    #
    # Both measures are over the WHOLE filtered list, never the visible slice: a width derived
    # from what is on screen makes the column jitter as the list scrolls.
    PROVIDER_COL_MIN = 17

    # Where DESTINATION starts, relative to the table's left edge.
    DEST_COL_X = 36

    # The narrowest DESTINATION worth keeping. Under this the right-anchored PROVIDER is what
    # gives way — the destination is the evidence and the provider is a label, the same
    # priority `provider_col_w` spends its slack on.
    DEST_COL_MIN = 6

    # A fixed-offset cell's width, bounded by the table's right edge. `Screen#text`'s own
    # `width:` default is the whole SCREEN, so every cell laid out from a constant offset needs
    # this or it paints over the card border on a pane narrower than the constants assume.
    private def cell_w(rect : Rect, x : Int32, want : Int32) : Int32
      { {rect.right - x, want}.min, 0 }.max
    end

    # Where DESTINATION starts and how wide DESTINATION / PROVIDER may run — {dest_x, dest_w,
    # prov_w}, PROVIDER right-anchored at `rect.right - prov_w`. Shared by the header and the
    # rows, which used to compute their own and disagree: the header drew both labels flat out
    # and the rows floored DESTINATION at 6 columns whatever was left, so on a narrow pane the
    # right-anchored PROVIDER started LEFT of DESTINATION (and left of SOURCE) and the three
    # runs overwrote each other. PROVIDER drops rather than displacing the destination.
    private def dest_provider_layout(rect : Rect, pw : Int32) : {Int32, Int32, Int32}
      dest_x = rect.x + DEST_COL_X
      avail = {rect.right - dest_x, 0}.max
      # -1 for the blank column between the two variable-width runs, so a destination that
      # fills its cell does not read as one token with the provider behind it.
      return {dest_x, avail, 0} if avail - pw - 1 < DEST_COL_MIN
      {dest_x, avail - pw - 1, pw}
    end

    private def provider_col_w(inner : Rect, dest_need : Int32, widest : Int32) : Int32
      # -1 for the blank column `draw_callback_row` keeps between the two runs.
      slack = inner.w - DEST_COL_X - 1 - dest_need
      # TIME is served from the slack before PROVIDER grows into it (see #callback_cols).
      slack -= TIME_COL_W + 1 if slack - TIME_COL_W - 1 >= PROVIDER_COL_MIN
      widest.clamp(PROVIDER_COL_MIN, {slack, PROVIDER_COL_MIN}.max)
    end

    # The widest {destination, provider} of `rows` — `ordered_callbacks`, whose memo this shares.
    private def col_need(rows : Array(CbRow)) : {Int32, Int32}
      @col_need ||= {
        rows.max_of? { |r| Screen.draw_width(r.destination) } || 0,
        rows.max_of? { |r| Screen.draw_width(r.provider) } || 0,
      }
    end

    # `MM-DD HH:MM:SS`, local: History's TIME, so a callback can be matched to a send by eye.
    TIME_COL_W = 14

    # {dest_x, dest_w, time_w, prov_w}. TIME sits left of PROVIDER and takes only what the
    # widest DESTINATION does not need, so at a narrow width it is the first column to go
    # (an 80-column pane keeps the destination it had); PROVIDER goes next, as before.
    private def callback_cols(rect : Rect, rows : Array(CbRow)) : {Int32, Int32, Int32, Int32}
      dest_need, prov_need = col_need(rows)
      dest_x, dest_w, prov_w = dest_provider_layout(rect, provider_col_w(rect, dest_need, prov_need))
      return {dest_x, dest_w, 0, prov_w} if prov_w == 0 || dest_w - TIME_COL_W - 1 < {dest_need, DEST_COL_MIN}.max
      {dest_x, dest_w - TIME_COL_W - 1, TIME_COL_W, prov_w}
    end

    private def cb_time(row : CbRow) : String
      LocalTime.of(row.at).to_s(LocalTime::LIST)
    end

    private def draw_callback_row(screen : Screen, rect : Rect, py : Int32, row : CbRow, sel : Bool,
                                  focused : Bool, cols : {Int32, Int32, Int32, Int32}) : Nil
      bg = sel ? (focused ? Theme.accent_bg : Theme.selection_dim) : Theme.bg
      screen.fill(Rect.new(rect.x, py, rect.w, 1), bg)
      screen.cell(rect.x, py, sel ? '▎' : ' ', Theme.accent, bg)
      screen.text(rect.x + 2, py, row.protocol, protocol_hue(row.protocol), bg, width: cell_w(rect, rect.x + 2, 6))
      screen.text(rect.x + 9, py, row.method || "—", Theme.text, bg, width: cell_w(rect, rect.x + 9, 8))
      screen.text(rect.x + 18, py, row.source || "—", Theme.accent, bg, width: cell_w(rect, rect.x + 18, 17))
      dest_x, dest_w, time_w, prov_w = cols
      screen.text(dest_x, py, row.destination, sel ? Theme.text_bright : Theme.text, bg, width: dest_w) if dest_w > 0
      screen.text(dest_x + dest_w + 1, py, cb_time(row), Theme.muted, bg, width: time_w) if time_w > 0
      screen.text(rect.right - prov_w, py, row.provider, Theme.muted, bg, width: prov_w) if prov_w > 0
    end

    private def protocol_hue(proto : String) : Color
      case proto.downcase
      when "http", "https" then Theme.accent
      when "dns"           then Theme.green
      when "smtp", "smb"   then Theme.yellow
      else                      Theme.text
      end
    end

    private def render_callback_detail(screen : Screen, rect : Rect, row : CbRow, focused : Bool) : Nil
      Frame.card(screen, rect, "#{row.protocol.upcase} · #{row.destination}", border: focused ? Theme.focus_gold : Theme.border, bg: Theme.bg)
      inner = rect.inset(1, 1)
      meta = "from #{row.source || "?"} · provider #{row.provider} · #{cb_time(row)}"
      screen.text(inner.x + 1, inner.y, meta, Theme.muted, Theme.bg, width: inner.w - 2)
      body = Rect.new(inner.x, inner.y + 2, inner.w, inner.h - 2)
      return if body.h <= 0 # collapsed pane (tiny terminal): a negative slice count would raise
      sync_cb_pane(row)
      @cb_pane.render(screen, Rect.new(body.x + 1, body.y, {body.w - 2, 0}.max, body.h), focused)
    end

    # The raw callback as text: request, then the response when the provider captured one. The
    # copy payload and the caret's coordinate system, in one place so the draw and a `y` cannot
    # disagree about what "this callback" is.
    private def cb_detail_text(row : CbRow) : String
      return UNREADABLE unless raw = callback_raw(row)
      req, resp = raw
      resp ? "#{req}\n\n--- response ---\n#{resp}" : req
    end

    UNREADABLE = "(this callback could not be read from the project DB — close it and open it again)"

    # Read and laid out once per callback opened, not per frame: a raw side can be megabytes,
    # and neither side of a filed callback changes.
    private def sync_cb_pane(row : CbRow) : Nil
      return if @cb_pane_key == row.key
      @cb_pane.source(cb_detail_text(row).split('\n'))
      @cb_pane_key = row.key
    end

    private def open_detail : Nil
      @cb_detail = true
      @cb_pane.reset # a different callback renumbers every line
    end

    # Takes the text with it: the list needs none of it.
    private def close_detail : Nil
      @cb_detail = false
      @cb_pane_key = nil
      @cb_pane.source([] of String)
    end

    # Run `blk` with the detail pane pointed at the open callback. Every gesture and every verb
    # goes through it, so none can act on a pane sourced from a different row.
    private def with_cb_pane(&) : Nil
      return unless @cb_detail
      row = selected_callback || return
      sync_cb_pane(row)
      yield
    end

    private def render_providers(screen : Screen, rect : Rect, focused : Bool) : Nil
      # No border TITLE: the sub-tab strip one row above already reads `Providers`, and a card
      # repeating it printed the word twice in two rows. The count still rides the border.
      Frame.card(screen, rect, border: Frame.pane_border(focused), bg: Theme.bg)
      Frame.border_meta(screen, rect, "", @providers.size.to_s)
      inner = rect.inset(1, 1)
      if @providers.empty?
        screen.text(inner.x + 1, inner.y, "no providers — press a to add one (interactsh is prefilled)", Theme.muted, Theme.bg, width: inner.w - 2)
        return
      end
      screen.text(inner.x + 2, inner.y, "NAME", Theme.muted, Theme.bg)
      screen.text(inner.x + 19, inner.y, "SCOPE", Theme.muted, Theme.bg)
      screen.text(inner.x + 27, inner.y, "TYPE", Theme.muted, Theme.bg)
      screen.text(inner.x + 41, inner.y, "HOST", Theme.muted, Theme.bg)
      screen.text(inner.right - 8, inner.y, "ENABLED", Theme.muted, Theme.bg)
      rows = Rect.new(inner.x, inner.y + 1, inner.w, inner.h - 1)
      return if rows.h <= 0 # collapsed pane (tiny terminal): a negative slice count would raise
      sync_prov_scroll(rows.h)
      @providers[@prov_scroll, rows.h]?.try &.each_with_index do |p, i|
        py = rows.y + i
        abs = @prov_scroll + i
        sel = abs == @prov_sel
        bg = sel ? (focused ? Theme.accent_bg : Theme.selection_dim) : Theme.bg
        screen.fill(Rect.new(rows.x, py, rows.w, 1), bg)
        screen.cell(rows.x, py, sel ? '▎' : ' ', Theme.accent, bg)
        screen.text(rows.x + 2, py, p.name, sel ? Theme.text_bright : Theme.text, bg, width: 16)
        screen.text(rows.x + 19, py, p.global? ? "GLOBAL" : "PROJECT", p.global? ? Theme.yellow : Theme.muted, bg, width: 7)
        kind_label = Oast::ProviderKind.parse?(p.kind).try(&.label) || p.kind
        screen.text(rows.x + 27, py, kind_label, Theme.accent, bg, width: 13)
        hw = {rows.right - 10 - (rows.x + 41), 6}.max
        screen.text(rows.x + 41, py, p.host, Theme.text, bg, width: hw)
        listening = @listeners.any? { |l| l.provider_key == p.key && l.active? }
        badge = p.enabled ? (listening ? "● live" : "on") : "off"
        screen.text(rows.right - 8, py, badge, p.enabled ? Theme.green : Theme.muted, bg)
      end
    end

    # Keep @prov_sel within the visible provider window (both directions), then clamp — so a
    # selection taller than the pane scrolls into view instead of vanishing off the bottom.
    private def sync_prov_scroll(visible : Int32) : Nil
      @prov_scroll = Viewport.scroll_to_show(@prov_sel, @prov_scroll, visible, @providers.size)
    end

    private def selected_callback : CbRow?
      ordered_callbacks[@cb_sel]?
    end

    # The callbacks in display order (newest first), narrowed by the filter. Memoized on
    # (callbacks version, filter) so the per-render reverse — and the filter scan below — run
    # once per change instead of several times each render frame + drain tick. `@callbacks`
    # stays the master store so live inserts still land and simply re-filter next version.
    private def ordered_callbacks : Array(CbRow)
      key = {@cb_version, @filter.value, @payload_pick}
      if (cached = @ordered_cache) && @ordered_cache_key == key
        return cached
      end
      result = filtered_callbacks.reverse
      @ordered_cache = result
      @col_need = nil
      @ordered_cache_key = key
      result
    end

    private def filtered_callbacks : Array(CbRow)
      key = {@cb_version, @filter.value, @payload_pick}
      if (cached = @filtered_cache) && @filtered_cache_key == key
        return cached
      end
      ep = enabled_providers
      selected_prov = (@payload_pick > 0 && @payload_pick <= ep.size) ? ep[@payload_pick - 1] : nil
      base_list = if prov = selected_prov
                    @callbacks.select { |r| r.provider == prov.name }
                  else
                    @callbacks
                  end
      q = @filter.value.strip.downcase
      result = q.empty? ? base_list : base_list.select { |r| callback_matches?(r, q) }
      @filtered_cache = result
      @filtered_cache_key = key
      result
    end

    private def callback_matches?(r : CbRow, q : String) : Bool
      r.protocol.downcase.includes?(q) ||
        (r.method.try(&.downcase.includes?(q)) || false) ||
        (r.source.try(&.downcase.includes?(q)) || false) ||
        r.destination.downcase.includes?(q) ||
        r.provider.downcase.includes?(q)
    end

    # --- filter bar (a text sub-mode; the shell claims it before the focus ring, exactly
    # like the History/Intercept filter). ---
    def start_cb_filter : Nil
      @filter_editing = true
      @filter.end_of_line
    end

    def cb_filter_editing? : Bool
      @filter_editing
    end

    def handle_cb_filter_key(ev : Termisu::Event::Key) : Bool
      key = ev.key
      if key.enter?
        @filter_editing = false # keep the query, leave edit mode
      elsif key.escape?
        clear_cb_filter
      else
        @filter.handle_edit_key(ev)
      end
      @cb_sel = @cb_sel.clamp(0, {filtered_callbacks.size - 1, 0}.max)
      @cb_scroll = 0
      true
    end

    private def clear_cb_filter : Nil
      @filter.set("")
      @filter_editing = false
      @cb_sel = 0
      @cb_scroll = 0
    end

    # =========================================================================
    # Input
    # =========================================================================

    # The Callbacks `/` free-text filter.
    def body_takes_text? : Bool
      cb_filter_editing?
    end

    def handle_body_key(ev : Termisu::Event::Key) : Bool
      key = ev.key
      if key.space? && !ev.ctrl? && !ev.alt?
        @host.open_space_menu
        return true
      end
      return false if ev.ctrl? || ev.alt? # ^R/^X etc. → keymap verbs
      callbacks_sub? ? handle_callbacks_key(ev) : handle_providers_key(ev)
    end

    private def handle_callbacks_key(ev : Termisu::Event::Key) : Bool
      key = ev.key
      c = ev.char || key.to_char
      if @cb_detail
        case
        when key.escape?, key.left?, key.lower_h?
          close_detail
        when key.up?, key.lower_k?
          # At the top the ↑ still closes the detail and leaves; below it the caret steps, so
          # ⇧↑ can grow a selection the way it does in every other read pane.
          if @cb_pane.at_top?
            close_detail
            @host.request_focus(:subtabs)
          else
            with_cb_pane { @cb_pane.move(-1, 0, selecting: ev.shift?) }
          end
        when key.down?, key.lower_j? then with_cb_pane { @cb_pane.move(1, 0, selecting: ev.shift?) }
        else
          # Home / End / PgUp / PgDn, ⇧ extending — and FALL THROUGH on anything else, which is
          # what `x` (oast.select-line) and `y` (oast.copy-callback) need to reach the keymap.
          # `y` was raw-dispatched here until the audit: the verb showed as unbound in the
          # Hotkeys editor and a rebind moved nothing, because this arm ran first. Both are
          # plain chords gated on `oast_detail_readable?` now, so this pane's footer — `y copy
          # · x line` — names two keys the editor owns. The old unconditional `return true`
          # swallowed every unhandled key, which is what had made `x` dead here as well.
          # Same fall-through the list below hands `g`/`r`/`a` to the keymap with.
          handled = false
          with_cb_pane { handled = @cb_pane.motion_key(ev) }
          return handled
        end
        return true
      end
      case
      when key.escape?             then @host.request_focus(:subtabs)
      when key.up?, key.lower_k?   then cb_row_up
      when key.down?, key.lower_j? then @cb_sel = {@cb_sel + 1, {filtered_callbacks.size - 1, 0}.max}.min
      when key.left?               then cycle_provider(-1)
      when key.right?              then cycle_provider(1)
      when key.enter?
        open_detail if selected_callback
        # The LIST's `y` stays controller-local, alone in this file now. `oast.copy-callback`
        # holds the scope's real `y` chord and `validate_chords!` allows exactly one per scope
        # — the keymap has no focus dimension — so `oast.copy` keeps its 'y' MENU letter and
        # this arm, which runs before the keymap and is therefore what the list actually does.
        # The two are opposite directions of one interaction (the payload gori sent vs. what
        # came back), so they are not one verb, and the menu has to keep saying which is which.
      when c == 'y' then copy_payload
        # `g` (get payload), `r` (resume) and `a` (add issue) are NOT claimed here: each can open
        # an overlay, which a controller cannot do, so they stay verbs with plain chords and reach
        # the keymap through the `return false` below — the same fall-through every unhandled key
        # takes. `g` used to be claimed here, back when its only "All" answer was a status line.
      else return false
      end
      sync_scroll
      true
    end

    # ↑/k at the top row pops focus up to the sub-tab strip (like Miner/History); otherwise
    # move the selection up.
    private def cb_row_up : Nil
      if @cb_sel <= 0
        @host.request_focus(:subtabs)
      else
        @cb_sel -= 1
      end
    end

    private def prov_row_up : Nil
      if @prov_sel <= 0
        @host.request_focus(:subtabs)
      else
        @prov_sel -= 1
      end
    end

    def body_scroll(delta : Int32) : Bool
      if callbacks_sub?
        return false if @cb_detail || @filter_editing
        max = {filtered_callbacks.size - 1, 0}.max
        @cb_sel = (@cb_sel + delta).clamp(0, max)
        sync_scroll
        return true
      end
      max = {@providers.size - 1, 0}.max
      @prov_sel = (@prov_sel + delta).clamp(0, max)
      true
    end

    private def handle_providers_key(ev : Termisu::Event::Key) : Bool
      key = ev.key
      case
      when key.escape?             then @host.request_focus(:subtabs)
      when key.up?, key.lower_k?   then prov_row_up
      when key.down?, key.lower_j? then @prov_sel = {@prov_sel + 1, {@providers.size - 1, 0}.max}.min
      when key.enter?              then open_edit_provider
        # `a`/`e`/`x`/`d` are chords now (`verbs/oast.cr`) — they fall through to the keymap.
      else return false
      end
      true
    end

    private def cycle_provider(dir : Int32) : Nil
      ep = enabled_providers
      return if ep.empty?
      total_choices = ep.size + 1
      @payload_pick = (@payload_pick + dir) % total_choices
      clamp_selection
    end

    private def sync_scroll : Nil
      # keep selection visible in the table (approximate; render clamps precisely)
      @cb_sel = @cb_sel.clamp(0, {filtered_callbacks.size - 1, 0}.max)
      if @cb_sel < @cb_scroll
        @cb_scroll = @cb_sel
      end
    end

    private def clamp_selection : Nil
      @cb_sel = @cb_sel.clamp(0, {filtered_callbacks.size - 1, 0}.max)
      @prov_sel = @prov_sel.clamp(0, {@providers.size - 1, 0}.max)
      ep = enabled_providers
      @payload_pick = @payload_pick.clamp(0, ep.empty? ? 0 : ep.size)
    end

    def handle_click(rect : Rect, mx : Int32, my : Int32) : Bool
      @host.focus_body
      content = BodyChrome.content_rect(rect, tab: tab, strip: true, shell: body_shell?)
      if callbacks_sub?
        click_callbacks(content, mx, my)
      else
        click_providers(content, mx, my)
      end
      true
    end

    # Callbacks list: filter bar starts `/` edit; rows use History/Probe select-first
    # (first click selects, second click on the selected row opens detail — same as ↵).
    # Detail view itself is key-driven (like Probe).
    private def click_callbacks(content : Rect, mx : Int32, my : Int32) : Nil
      return if @cb_detail
      return if content.h < 2
      # payload bar (2 rows) — no row action; under it the table card, with the filter's row
      # above it only while that is being typed in.
      return unless table = callbacks_table(content)
      # The card's top border, where the resting filter rides: a click there opens it.
      if my == table.y
        start_cb_filter unless @filter_editing
        return
      end
      return unless idx = callback_row_at(table, mx, my)
      @filter_editing = false # a row click commits the filter, like History's list click
      if idx == @cb_sel
        open_detail
      else
        @cb_sel = idx
        sync_scroll
      end
    end

    # The CALLBACKS table card's rect inside `content` — under the two-row payload bar, and
    # under the filter's row while that is being typed in — or nil when the pane is too short
    # for one. The single derivation the render, the click and the double-click share.
    private def callbacks_table(content : Rect) : Rect?
      return nil if content.h < 2
      body = Rect.new(content.x, content.y + 2, content.w, content.h - 2)
      return nil if body.h < 1
      @filter_editing && body.h >= 2 ? Rect.new(body.x, body.y + 1, body.w, body.h - 1) : body
    end

    # A double-click on a callback row runs ↵ on it (#969's contract): select and open the
    # detail in one gesture, where the click's select-then-open needs two.
    def handle_double_click(rect : Rect, mx : Int32, my : Int32) : Bool
      return false unless callbacks_sub? && !@cb_detail
      content = BodyChrome.content_rect(rect, tab: tab, strip: true, shell: body_shell?)
      return false unless (table = callbacks_table(content)) && (idx = callback_row_at(table, mx, my))
      @host.focus_body
      @filter_editing = false
      @cb_sel = idx
      sync_scroll
      open_detail
      true
    end

    # Hit-test a click against the CALLBACKS table card (mirrors render_callback_table).
    private def callback_row_at(table : Rect, mx : Int32, my : Int32) : Int32?
      return nil if table.empty? || !table.contains?(mx, my)
      inner = table.inset(1, 1)
      rows = Rect.new(inner.x, inner.y + 1, inner.w, {inner.h - 1, 0}.max)
      return nil if rows.empty? || my < rows.y || my >= rows.bottom
      return nil if mx < rows.x || mx >= rows.right
      visible = rows.h
      return nil if visible <= 0
      ordered = ordered_callbacks
      # The SAME derivation render_callback_table runs, into a LOCAL — a hit-test must invert
      # the window, never move it (a click that scrolled the pane it is measuring would pick
      # the row that slid under the cursor).
      scroll = Viewport.scroll_to_show(@cb_sel, @cb_scroll, visible, ordered.size)
      abs = scroll + (my - rows.y)
      abs >= 0 && abs < ordered.size ? abs : nil
    end

    # Providers list: select-first; a second click on the selected row opens the editor (↵/e).
    private def click_providers(content : Rect, mx : Int32, my : Int32) : Nil
      return unless idx = provider_row_at(content, mx, my)
      if idx == @prov_sel
        open_edit_provider
      else
        @prov_sel = idx
      end
    end

    # Hit-test a click against the PROVIDERS table card (mirrors render_providers).
    private def provider_row_at(content : Rect, mx : Int32, my : Int32) : Int32?
      return nil if content.empty? || !content.contains?(mx, my)
      inner = content.inset(1, 1)
      rows = Rect.new(inner.x, inner.y + 1, inner.w, {inner.h - 1, 0}.max)
      return nil if rows.empty? || my < rows.y || my >= rows.bottom
      return nil if mx < rows.x || mx >= rows.right
      visible = rows.h
      return nil if visible <= 0
      # The SAME derivation `sync_prov_scroll` runs, into a LOCAL — see callback_row_at.
      scroll = Viewport.scroll_to_show(@prov_sel, @prov_scroll, visible, @providers.size)
      abs = scroll + (my - rows.y)
      abs >= 0 && abs < @providers.size ? abs : nil
    end

    def handle_wheel(step : Int32) : Bool
      if callbacks_sub?
        if @cb_detail
          with_cb_pane { @cb_pane.scroll_view(step) }
        else
          @cb_sel = (@cb_sel + step).clamp(0, {filtered_callbacks.size - 1, 0}.max)
          sync_scroll
        end
      else
        @prov_sel = (@prov_sel + step).clamp(0, {@providers.size - 1, 0}.max)
      end
      true
    end

    # =========================================================================
    # Background drain (called each run-loop tick by the Runner)
    # =========================================================================

    def drain_events : Bool
      applied = false
      applied = true if drain_registrations
      applied = true if drain_releases
      applied = true if take_events
      retry_unsaved
      heartbeat_active_sessions
      track_listener_health
      applied
    end

    # One tick's worth of what the pollers sent. True when there was any.
    private def take_events : Bool
      return false if @oast_events.closed?
      batch = nil.as(Array(Store::OastCallbackRecord)?)
      n = bytes = 0
      while n < DRAIN_CAP && bytes < DRAIN_BYTES && (ev = poll(@oast_events))
        n += 1
        case ev
        when Oast::OastErrorEvent
          # Keep the provider's own sentence — a rotated token, a correlation id the server has
          # forgotten — for `track_listener_health` to name in its notification. The status line
          # alone is the transient half of this report.
          @poll_error[ev.session_id] = ev.message
          @host.status("OAST poll error: #{ev.message}")
        when Oast::CallbackEvent
          cb = Oast::Sessions.callback_record(ev.session_id, ev.interaction)
          bytes += cb.raw_request.size + (cb.raw_response.try(&.size) || 0)
          (batch ||= [] of Store::OastCallbackRecord) << cb
        end
      end
      file_callbacks(batch) if batch
      n > 0
    end

    # Announce a listener that has STOPPED reaching its provider, once per transition.
    #
    # "Nothing came back" and "the server refused us" are the two states an out-of-band
    # listener must never conflate — `Provider#poll` raises rather than answer an empty batch
    # for exactly that reason — and the operator is the consumer that most needs the
    # distinction: a rotated api key or an expired webhook token stops the listener being a
    # listener, and every payload already planted then calls home to nobody while the tab looks
    # busy. The only signal was the "OAST poll error" status line `apply_callback` writes,
    # which the next status write scrolls away and which never fires at all off-tab.
    #
    # A notification, like `drain_releases`', and for the same reason: the fact outlives the
    # moment. Edge-triggered on both sides — one warning when it goes deaf, one note when it
    # comes back — so a provider erroring every POLL_INTERVAL cannot flood the ring.
    #
    # This runs on every run-loop tick, so the ordinary state — no listener, nothing tracked —
    # returns before allocating anything.
    private def track_listener_health : Nil
      return if @listeners.empty? && @deaf.empty? && @poll_error.empty?
      @listeners.each do |l|
        next unless l.active?
        sid = l.session.id
        if l.answering?
          next unless @deaf.delete(sid)
          @host.notifications.push(:success,
            "OAST listener #{l.provider_label} is answering again",
            Jobs::Goto.new(:oast), source: "oast")
        else
          next unless @deaf.add?(sid)
          why = @poll_error[sid]?
          @host.notifications.push(:warn,
            "OAST listener #{l.provider_label} is NOT reaching its provider#{why ? " (#{why})" : ""} — " \
            "payloads minted from it are calling home to nobody",
            Jobs::Goto.new(:oast), source: "oast")
        end
      end
      return if @deaf.empty? && @poll_error.empty?
      # A listener that was stopped or released takes its flags with it, so a later session
      # cannot inherit a stale "already announced" for a row id SQLite handed out again.
      keys = @listeners.map(&.session.id).to_set
      @deaf.select!(&.in?(keys))
      @poll_error.select! { |sid, _| keys.includes?(sid) }
    end

    # Keep each live session's `last_poll_at` fresh so the probe OOB minter (Oast::StoreMinter)
    # can tell a session that is being polled from one that was started and stopped. Runs off-tab
    # too — drain_events is called every tick regardless of focus — which is the point: you start
    # a listener here, switch tabs, and a probe scan still mints against it. Throttled to
    # SESSION_HEARTBEAT and skipped entirely when nothing is listening, so an idle project writes
    # nothing. Does not mark the tick `applied`: it changes no on-screen state.
    #
    # `answering?`, not `active?`. The stamp is a LIVENESS signal, not a "we tried" counter: the
    # minter plants payloads against the most-recently-polled session, so a listener whose
    # endpoint 401s (a rotated api key) or 404s (an expired webhook token) on every tick used to
    # keep winning that pick — and win it harder the longer it stayed broken — while every blind
    # SSRF/XXE payload it minted called home to nobody and the scan reported clean. A failing
    # poll must leave the row looking exactly as stale as the listener behind it is, which is the
    # rule `gori run oast resume` already follows (it stamps only for a poll that answered).
    private def heartbeat_active_sessions : Nil
      return if @listeners.empty?
      now = Time.instant
      return if now - @last_session_heartbeat < SESSION_HEARTBEAT
      @last_session_heartbeat = now
      @host.session.store.touch_oast_sessions(@listeners.select(&.answering?).map(&.session.id))
    end

    # Move @cb_sel back onto the callback identified by `key` after live inserts shifted the
    # display indices. No-op if it was filtered out (the clamp in render keeps @cb_sel in range).
    private def reanchor_callback_selection(key : {Int64, String}) : Nil
      if idx = ordered_callbacks.index { |c| c.key == key }
        @cb_sel = idx
      end
    end

    private def drain_registrations : Bool
      applied = false
      while reg = poll(@reg_events)
        apply_registration(reg)
        applied = true
      end
      applied
    end

    # Say what the deregister actually did. A failure is a NOTIFICATION as well as a status
    # line: the operator pressed `x` in the resume picker and moved on, and the thing they need
    # to know is that a correlation id they believe is gone is still live on a third-party
    # server with their payloads pointed at it — that must not scroll past in the status bar.
    private def drain_releases : Bool
      applied = false
      while res = poll(@release_events)
        callbacks = @host.session.store.oast_callback_count(res.session_id)
        msg = Oast::Sessions.release_message(res.outcome, res.kind_label, res.session_id, callbacks)
        # The shared sentence names the provider and the consequence; the exception text is the
        # one thing it cannot know, so a Failed outcome carries it too.
        msg = "#{msg} (#{res.error})" if res.error
        @host.status(msg)
        # A listener that is still live is the notification-worthy half — `Released` and
        # `NoServerState` both mean nothing of the operator's is still collecting.
        unless res.outcome.torn_down?
          @host.notifications.push(:warn, msg, Jobs::Goto.new(:oast), source: "oast")
        end
        applied = true
      end
      applied
    end

    # Registration resolved (ok or err): clear its in-flight guard, unless a newer round trip for
    # the same key took the slot after this one was cancelled. True when ^X or `stop_all`
    # cancelled it — dropped, and a fresh registration released (nothing kept it).
    private def settle_in_flight(reg : RegResult) : Bool
      @registering.delete(reg.provider_key) if @registering[reg.provider_key]?.try(&.same?(reg.cancel))
      return false unless reg.cancel[0]
      deregister(reg.provider, reg.session) if reg.is_a?(RegOk) && !reg.resumed
      true
    end

    private def apply_registration(reg : RegResult) : Nil
      return if settle_in_flight(reg)
      case reg
      when RegErr
        # BOTH, and the notification is the one that matters. The failure message now names the
        # stage that broke and the remedy that fits it (a CA bundle for a rejected chain, a
        # resolver for a name that never resolved — see `HttpTransport`), and that sentence is
        # longer than a status line, which truncates exactly the half worth reading. The status
        # line stays for the operator watching the screen this second; the notification is where
        # the remedy survives being pushed off by the next status write (#1020).
        @host.status("OAST register failed (#{reg.provider_label}): #{reg.message}")
        @host.notifications.push(:warn,
          "OAST register failed (#{reg.provider_label}): #{reg.message}",
          Jobs::Goto.new(:oast), source: "oast")
      when RegOk
        unless @providers.any? { |p| p.key == reg.provider_key && p.enabled }
          # The provider was deleted, disabled or scope-migrated while the round trip was in
          # flight. Deleted, its key resolves to nothing; disabled, it leaves every picker
          # (see `toggle_provider`). Either way a Listener built from it could never be
          # found/stopped again. Drop the result rather than leak an
          # unreachable poller.
          #
          # A FRESH registration is also deregistered here, and only a fresh one: nothing about
          # it is worth keeping — it has no row, so the resume picker could never offer it, and
          # no payload was handed out. A RESUMED session is the opposite on every count. It has
          # a row, it has callbacks, and its payloads are planted out in the world right now;
          # releasing that server state because a provider row vanished mid-flight would throw
          # away exactly what the operator asked to get back. Re-add the provider and resume.
          deregister(reg.provider, reg.session) unless reg.resumed
          return @host.status("OAST #{reg.resumed ? "resume" : "register"} for #{reg.provider_label} finished after its provider was removed or disabled — discarded")
        end
        # A resume already HAS its row (see RegOk#resumed); only a fresh registration inserts.
        unless reg.resumed
          row = @host.session.store.insert_oast_session(reg.db_provider_id,
            reg.session.kind.label, reg.session.server_url, reg.session.correlation_id,
            reg.session.secret, reg.session.private_key_pem, reg.session.token,
            provider_key: Oast::Sessions.recorded_key(reg.provider_key))
          if row == 0
            # Same guard as MCP and `gori run oast --save`: an unsaved session could never be
            # resumed, and its callbacks would land under session_id 0.
            deregister(reg.provider, reg.session)
            return @host.status("OAST register for #{reg.provider_label} NOT saved (project busy or unwritable) — released; retry")
          end
          reg.session.id = row
        end
        id = reg.session.id
        listener = Listener.new(reg.session, reg.provider, reg.provider_key, reg.provider_label)
        listener.job_id = @host.jobs.start(:oast, "OAST #{reg.provider_label}", goto: Jobs::Goto.new(:oast))
        listener.poller = start_poller(reg)
        @listeners << listener
        @session_label[id] = reg.provider_label
        # Mark the session live NOW so a probe scan in the ≤SESSION_HEARTBEAT window before the
        # first heartbeat still mints against it rather than an older polled session.
        @host.session.store.touch_oast_session(id)
        # Arm the live probe analyzer's OAST minter against this session. It is resolved once at
        # construction and otherwise only on a Rules-tab edit, so a project opened with no
        # session left the out-of-band probe rules (blind SSRF/XXE/command-injection/RFI) INERT with
        # a listener running here until a restart — the callbacks arrived nowhere and the active
        # scan read clean. Both a fresh register and a resume land here, and this is past the
        # discard early-return above, so a listener whose provider vanished mid-flight never arms.
        @host.session.probe.rearm_out_of_band
        if reg.want_payload
          deliver_payload(reg.provider.generate_payload(reg.session))
        elsif reg.resumed
          # Name the hits already on file. A resume that only said "listening" would look
          # identical to a fresh register, and the whole point of the action is that this
          # session has a history — and payloads still out there — that a new one does not.
          @host.status("resumed #{reg.provider_label} session ##{id} (#{callbacks_for(id)} callbacks so far)")
        else
          @host.status("listening with #{reg.provider_label}")
        end
      end
    end

    # File one tick's callbacks — one commit for all of them, since each commit waits on the
    # disk — and show the ones this pane has not. What the DB refuses is shown all the same and
    # held in @unsaved: the provider has already handed it over and will not again.
    private def file_callbacks(batch : Array(Store::OastCallbackRecord)) : Nil
      # Pin the callback selection to the SAME callback across live inserts: each new callback
      # prepends to the newest-first display and shifts every index down, so a bare @cb_sel would
      # silently slide onto a neighbor (and flip an open detail). Capture its stable key, re-resolve.
      sel_key = selected_callback.try(&.key)
      ids = save_callbacks(batch)
      shown = ids ? show_saved(batch, ids) : show_refused(batch)
      unless shown.empty?
        trim_callbacks
        announce_window_cap
        @cb_version += 1
      end
      reanchor_callback_selection(sel_key) if sel_key # a held row that settled may have moved it too
      announce_callbacks(shown)
    end

    private def show_saved(batch : Array(Store::OastCallbackRecord), ids : Array(Int64)) : Array(CbRow)
      shown = [] of CbRow
      batch.each_with_index do |cb, i|
        key = {cb.session_id, cb.provider_uid}
        next settle_unsaved(key, ids[i]) if @unsaved.has_key?(key)
        next unless claim_id?(ids[i])
        shown << cb_row(cb).copy_with(id: ids[i])
        show_callback(shown.last)
      end
      shown
    end

    # With no id to go by, a callback is told from the ones listed by its key: a provider that
    # keeps its log repeats what a peer process filed.
    private def show_refused(batch : Array(Store::OastCallbackRecord)) : Array(CbRow)
      listed = @callbacks.map(&.key).to_set
      shown = [] of CbRow
      batch.each do |cb|
        key = {cb.session_id, cb.provider_uid}
        next if @unsaved.has_key?(key) || !listed.add?(key)
        hold_unsaved(key, cb)
        shown << cb_row(cb)
        show_callback(shown.last)
      end
      shown
    end

    private def announce_callbacks(shown : Array(CbRow)) : Nil
      shown.map(&.session_id).uniq!.each do |sid|
        next unless listener = @listeners.find { |l| l.session.id == sid }
        @host.jobs.progress(listener.job_id, nil, nil, "#{callbacks_for(sid)} hits")
      end
      shown.each do |row|
        @host.notifications.push(:success, "OAST #{row.protocol.upcase} hit on #{row.provider} (#{row.source || "?"})",
          Jobs::Goto.new(:oast), source: "oast")
      end
    end

    # The rows `batch` is filed under, or nil when the DB refused it — or refused the last one
    # moments ago: a locked database is waited on once per rest, not once per tick.
    private def save_callbacks(batch : Array(Store::OastCallbackRecord)) : Array(Int64)?
      return if @save_again_at.try { |at| Time.instant < at }
      ids = @host.session.store.insert_oast_callbacks(batch)
      if ids
        @save_again_at = nil
        @save_rest = SAVE_RETRY
      else
        @save_again_at = Time.instant + @save_rest
        @save_rest = {@save_rest * 2, SAVE_RETRY_MAX}.min
      end
      ids
    end

    # Hold a refused callback whole, within the same bound the pane has.
    private def hold_unsaved(key : {Int64, String}, cb : Store::OastCallbackRecord) : Nil
      if @unsaved.empty?
        @host.notifications.push(:warn,
          "OAST callbacks could not be saved to the project DB (busy or unwritable) — kept in memory and retried",
          Jobs::Goto.new(:oast), source: "oast")
      end
      @unsaved[key] = cb
      @unsaved.shift if @unsaved.size > CALLBACK_CAP
    end

    # Try the callbacks the DB still owes a row, DRAIN_BYTES at a time.
    private def retry_unsaved : Nil
      return if @unsaved.empty?
      bytes = 0
      batch = @unsaved.values.take_while do |cb|
        fits = bytes < DRAIN_BYTES
        bytes += cb.raw_request.size + (cb.raw_response.try(&.size) || 0)
        fits
      end
      return unless ids = save_callbacks(batch)
      sel_key = selected_callback.try(&.key) # settling can drop a row; see file_callbacks
      batch.each_with_index { |cb, i| settle_unsaved({cb.session_id, cb.provider_uid}, ids[i]) }
      reanchor_callback_selection(sel_key) if sel_key
    end

    # A held callback has its row now: `id`. True when the list changed. The pane shows it
    # already, so nothing is announced; when the row was on file all along (evicted from the
    # window, so nothing here showed it), the held copy goes.
    private def settle_unsaved(key : {Int64, String}, id : Int64) : Bool
      @unsaved.delete(key)
      fresh = claim_id?(id)
      return false unless at = @callbacks.rindex { |r| r.id == 0 && r.key == key }
      if fresh
        @callbacks[at] = @callbacks[at].copy_with(id: id)
      else
        @callbacks.delete_at(at)
        @hits[key[0]] = callbacks_for(key[0]) - 1
      end
      @cb_version += 1
      true
    end

    private def start_poller(reg : RegOk) : Oast::Poller
      # What a resumed session has on file is not news, however often its provider repeats it.
      seen = reg.resumed ? Oast::Sessions.seen_uids(@host.session.store, reg.session.id) : Oast::SeenWindow(String).new
      Oast::Poller.new(reg.provider, reg.session, poll_http, POLL_INTERVAL, @oast_events, seen).tap(&.start)
    end

    # Say it ONCE, the first time a LIVE callback pushes a row off the window. The standing
    # marker in the CALLBACKS title only reaches an operator who is looking at the tab, and
    # the callbacks that get evicted are precisely the ones that arrived while they were
    # somewhere else — a cap the operator can only discover by noticing an absence is a silent
    # cap. Live path only, and not because reload's trim is less real — a cold open of a
    # project whose table already holds more than CALLBACK_CAP evicts too — but because that
    # operator is LOOKING at the pane and its title already carries the marker, while pushing a
    # note from `reload` would mean touching @host.notifications during construction. The flag
    # is sticky across reloads so a tab revisit cannot re-fire it.
    private def announce_window_cap : Nil
      return if @evict_announced || @evicted == 0
      @evict_announced = true
      @host.notifications.push(:warn,
        "OAST callbacks pane now shows the newest #{CALLBACK_CAP} — older ones stay in the project DB",
        Jobs::Goto.new(:oast), source: "oast")
    end

    # The hit count in the job note is the session's TOTAL, so it is counted separately rather
    # than read off the window: a listener whose counter walked BACKWARDS as it kept receiving
    # would be worse than no counter. One Int32 per session, so it costs nothing the labels
    # don't already cost.
    private def callbacks_for(sid : Int64) : Int32
      @hits[sid]? || 0
    end

    private def poll_http : Oast::Http
      Oast::HttpClient.new
    end

    # =========================================================================
    # Promote a callback to an Issue
    # =========================================================================

    # True when there is a callback to file an issue from — the verb's gate. Deliberately NOT
    # gated on the detail being open: the list row is the natural place to decide a callback
    # is real, and the drill-in is one ↵ further in.
    def callback_selected? : Bool
      callbacks_sub? && !selected_callback.nil?
    end

    # Prefill the NEW ISSUE form from the selected callback. A callback is the strongest
    # evidence this tool produces — the target's own infrastructure reached a server it had no
    # business reaching — and until now the only way to record one was to retype it: the tab
    # could copy the payload out and the raw interaction out, but not turn either into a
    # finding. The guide has linked "promote a confirmed callback into an Issue" the whole
    # time; this is that link.
    def callback_issue_draft : IssueDraft?
      row = selected_callback
      return nil unless row
      IssueDraft.new(issue_title_for(row), nil, issue_notes_for(row))
    end

    # "OAST DNS callback from 203.0.113.5" — protocol and source, the two facts that make the
    # finding legible in a list. Falls back to the destination when the provider reports no
    # source IP (webhook.site and postbin both can), so the title never trails off into "from".
    private def issue_title_for(row : CbRow) : String
      what = "OAST #{row.protocol.upcase} callback"
      if src = row.source.presence
        "#{what} from #{src}"
      else
        "#{what} on #{row.destination}"
      end
    end

    private def issue_notes_for(row : CbRow) : String
      String.build do |io|
        io << "Out-of-band callback received by gori's OAST listener.\n\n"
        io << "protocol:    " << Markdown.exact(row.protocol)
        row.method.try { |m| io << " (" << Markdown.exact(m) << ")" }
        io << '\n'
        io << "source:      " << (row.source.presence.try { |s| Markdown.exact(s) } || "unknown") << '\n'
        io << "destination: " << Markdown.exact(row.destination) << '\n'
        io << "provider:    " << Markdown.exact(row.provider) << '\n'
        io << "received:    " << row.at.to_rfc3339 << '\n'
        if raw = callback_raw(row)
          evidence_section(io, "raw request", raw[0])
          raw[1].try { |r| evidence_section(io, "raw response", r) }
        else
          io << "\n(the raw callback could not be read from the project DB)\n"
        end
      end
    end

    # One fenced evidence block, truncated at EVIDENCE_CAP and SAYING so when it truncates —
    # evidence that was silently cut is evidence you can draw the wrong conclusion from. Fenced
    # because anyone who reaches the payload's host writes it, and the notes are Markdown.
    private def evidence_section(io : IO, label : String, body : String) : Nil
      return if body.empty?
      io << "\n--- " << label << " ---\n"
      if body.bytesize > EVIDENCE_CAP
        # byte_slice, not `body[0, n]`: a raw interaction is bytes off the wire that were
        # never promised to be UTF-8, and `scrub` puts it back in a shape the notes column
        # and the Markdown export can both hold.
        io << Markdown.block(body.byte_slice(0, EVIDENCE_CAP).scrub)
        io << "… truncated at " << EVIDENCE_CAP << " bytes (full callback kept in the OAST tab)\n"
      else
        io << Markdown.block(body.scrub)
      end
    end

    # --- READ-pane delegators (the callback detail's read verbs + the Runner's read_* ladders) ---
    def oast_detail_readable? : Bool
      callbacks_sub? && @cb_detail && !selected_callback.nil?
    end

    def selection_active? : Bool
      @cb_detail && @cb_pane.selection?
    end

    def selection_text : String
      row = selected_callback
      return "" unless row && callbacks_sub? && @cb_detail
      sync_cb_pane(row)
      @cb_pane.copy_text
    end

    def select_line : Nil
      with_cb_pane { @cb_pane.select_line }
    end

    def clear_selection : Nil
      @cb_pane.clear_selection
    end

    # `y` inside the detail: the selection, or the whole callback. Distinct from the list's `y`,
    # which copies the PAYLOAD gori generated — the two are the opposite directions of the same
    # interaction, and an evidence tool must let you take what came BACK.
    def oast_detail_copy : Nil
      row = selected_callback
      return unless row && callbacks_sub? && @cb_detail
      sync_cb_pane(row)
      sel = @cb_pane.selection?
      text = sel ? @cb_pane.copy_text : @cb_pane.copy_all
      return if text.empty?
      copy_text(text, sel ? nil : "all")
    end
  end
end
