require "../tab_controller"
require "../traffic_empty_state"
require "../fuzzer_view"
require "../fuzz_exchange"
require "../clipboard"
require "./seeded_tool_tabs"
require "./request_editor_tab"
require "../../store"
require "../../fuzz"
require "../../hotkeys"
require "../../probe"
require "../../plural"

module Gori::Tui
  # One open Fuzzer session (a sub-tab under the Fuzzer tab). `flow_id` is the source
  # History flow (⇧I), or nil for a hand-authored session (^N). `db_id` is the
  # persisted `fuzz_sessions` row id (nil only if the store was closing).
  record FuzzerTab, view : FuzzerView, flow_id : Int64?, db_id : Int64?

  # The Fuzzer tab: a workbench of independent fuzz/intruder sessions (sub-tabs).
  # Mirrors RepeaterController (multi-session, sub-tab strip, save-on-leave, async drain),
  # but a run streams MANY results (blocking Result/Done sends — never dropped; only
  # Progress is droppable). The session (template+config) persists across reopen; the
  # results stay in-memory per session and the latest successfully saved snapshot is restored
  # asynchronously when a persisted session is first activated.
  class FuzzerController < TabController
    include RequestEditorTab
    include SeededToolTabs

    CONFIRM_THRESHOLD = 1000 # confirm before a run larger than this (or unknown size)

    # How long a close gesture may hold the RENDER fiber waiting for a worker to leave.
    # A worker can sit inside an in-flight request whose own timeout outlives any close, so
    # an open-ended wait here is a frozen TUI — no repaint, no input, not even ^C. Past the
    # deadline we let go: the view is already detached, the per-tick `drain_events` keeps
    # unblocking a producer parked on a send, `end_worker` still reclaims it, and the spool's
    # directory teardown is what actually reclaims the bytes.
    QUIESCE_DEADLINE = 2.seconds

    # How much of a saved run its loader reads before it lets the screen draw.
    LOAD_SLICE = 1_048_576_i64

    # Store work happens on fibers, but view/Jobs/toast mutations stay on the Runner fiber.
    # Carry view identity + generation so a completion cannot land on a later run.
    record SaveDone, view : FuzzerView, generation : Int64, job_id : Int32,
      run_id : Int64, written : Int64, error : String?
    # `window`, not its rows: `FuzzerResultWindow` carries which rows it projected to
    # metrics-only, and that bit does not survive being re-appended into another window.
    record LoadDone, view : FuzzerView, generation : Int64, job_id : Int32,
      session_id : Int64, automatic : Bool, run : Store::FuzzRunRecord?,
      window : FuzzerResultWindow, error : String?,
      clusters : Fuzz::Clusters? = nil
    # The run fiber's one report that the temporary archive stopped accepting rows. Sent at
    # the FIRST rejection, not at the end: a rejected append makes the whole run unsaveable,
    # and learning that after a 100k-request sweep is learning it too late to act on.
    record SpoolLost, view : FuzzerView, generation : Int64, reason : String
    alias IoEvent = SaveDone | LoadDone | SpoolLost
    private alias PaneState = {Symbol, Symbol, Bool, Bool}

    private class ResultIoCancelled < Exception
    end

    private class ResultCopyStopped < Exception
    end

    def initialize(host : Host)
      super(host)
      @sessions = [] of FuzzerTab
      # Bigger than Repeater's 8 — a run emits one event per request.
      @fuzz_events = Channel({FuzzerView, Fuzz::Event}).new(256)
      # Each run's newest counters, applied once per drain. Not in the channel above: a sweep
      # faster than the drain keeps that full, and the header then stood at the first snapshot.
      @run_progress = {} of FuzzerView => Fuzz::Progress
      # Rows of the drain under way, for the one Probe write it ends with (`probe_scan_rows`).
      @probe_rows = [] of Store::FlowDetail
      # `pane_state` as each automatic restore began, by session.
      @auto_load_panes = {} of Int64 => PaneState
      @fuzz_io_events = Channel(IoEvent).new(256)
      @auto_load_considered = Set(Int64).new
      @spool = Fuzz::Spool.new
      # `new_set_kind`'s memory: the last set added, and whether the List shortcut asked.
      @last_new_set = nil.as(SetSpec?)
      @list_requested = false
      @spool_runs = {} of FuzzerView => Fuzz::Spool::Run
      @workers = Hash(FuzzerView, Int32).new(0)
      @cancelled_views = Set(FuzzerView).new
      # Views whose close outran QUIESCE_DEADLINE. They stay cancelled until their last
      # worker leaves, and `end_worker` drops both references then — holding one for the
      # project's lifetime would pin that view's whole 64 MiB result window.
      @release_pending = Set(FuzzerView).new
      # The one deadline the tabs of a batch close share (`close_marked_fuzzers`).
      @close_deadline = nil.as(Time::Instant?)
      @closing = false
      @host.session.store.fuzz_sessions.each do |rec|
        view = new_fuzzer_view
        view.restore(rec)
        @sessions << FuzzerTab.new(view, rec.flow_id, rec.id)
      end
      @current_idx = @sessions.empty? ? -1 : 0
      auto_load_current_saved_run
    end

    def tab : Symbol
      :fuzzer
    end

    def command_scope : Verb::Scope
      Verb::Scope::Fuzzer
    end

    # --- shell-facing accessors ---
    def count : Int32
      @sessions.size
    end

    def empty? : Bool
      @sessions.empty?
    end

    def current_view : FuzzerView?
      current_tab_obj.try(&.view)
    end

    # Display… and Protocol… rows (#1274), for the session in front.
    def menu_state(verb_id : String) : String?
      return nil unless v = current_view
      case verb_id
      when "fuzz.matched"      then SpaceMenu.on_off(v.matched_only?)
      when "fuzz.dist"         then SpaceMenu.on_off(v.dist_shown?)
      when "fuzz.group"        then SpaceMenu.on_off(v.grouped?)
      when "fuzz.toggle-http2" then SpaceMenu.on_off(v.http2?)
      when "fuzz.toggle-http3" then SpaceMenu.on_off(v.http3?)
      when "fuzz.toggle-sni"   then SpaceMenu.on_off(!v.sni_override.nil?)
      end
    end

    # The ⌕ picker also searches each session's TEMPLATE (base hook, capped): a fuzz
    # session is findable by a header or §marker§ the operator remembers, not just the
    # request line its summary shows.
    def subtab_search_extras : Array(String)
      @sessions.map { |t| search_extra(t.view.template_text) }
    end

    def view_at(idx : Int32) : FuzzerView?
      (0 <= idx < @sessions.size) ? @sessions[idx].view : nil
    end

    # ^G/^F name the focused pane — the TEMPLATE editor and the RESULT detail, the tab's two
    # multi-line surfaces. TARGET is one line, CONFIG is a form and RESULTS is a table the
    # tab filters with its own `matched-only` + sort rather than a text find, so none of the
    # three has a line to jump to.
    #
    # The CHAIN sub-pane sits on top of the TEMPLATE column and takes its keys when active
    # (`chain_pane_active?`), so it is excluded for the same reason the Decoder's chain is:
    # the find prompt would search a document the pane is not editing.
    def goto_symbol : Symbol?
      return nil unless v = current_view
      return :fuzz_detail if v.focus == :detail
      :fuzz_template if v.focus == :template && !v.chain_pane_active?
    end

    def body_badge : Symbol
      v = current_view
      return :body unless v
      v.pane_insert?(v.focus) ? :editor : :body
    end

    def shortcut_hints(menu : HintRow::Menu? = nil) : HintRow
      row = HintRow.new(@host.session.registry, menu: menu, typing: body_takes_text?)
      unless v = current_view
        row.verb("fuzz.new", "New")
        row.menu_exit("Tabs")
        return row
      end
      return v.chain_hints if v.chain_pane_active?
      case v.focus
      when :target
        target_hints(row, v, "fuzz.toggle-sni", "fuzz.run", "Run", "Template")
      when :template
        template_hints(row, v)
      when :config
        config_hints(row, v.config_row)
      when :results
        results_hints(row, v)
      when :detail
        row.arrows("Move")
        row.arrows("Pane", horizontal: true)
        row.add("{ }", "Prev/Next", :secondary)
        row.command("f", "Find", :essential)
        row.menu_exit(selection_active? ? "Unmark" : "Back")
      else
        row.escape("Strip")
      end
      row
    end

    private def template_hints(row : HintRow, v : FuzzerView) : Nil
      if v.template_insert?
        insert_hints(row)
        row.verb("fuzz.run", "Run")
        row.verb("fuzz.automark", "Params", :extra)
        row.verb("fuzz.mark-word", "Word", :extra)
        row.verb("fuzz.insert-marker", "Point", :extra)
      else
        row.edit
        row.verb("fuzz.run", "Run")
        row.verb("fuzz.pretty-template", "Pretty", :secondary)
        row.verb("fuzz.mark-word", "Mark", :secondary) # one key to a position; ^T only opens one
        row.command("o", "Config", :secondary)
        row.menu_exit(selection_active? ? "Unmark" : "Strip")
      end
    end

    private def results_hints(row : HintRow, v : FuzzerView) : Nil
      if v.selected_result
        row.arrows("Select")
        row.enter("Detail")
      end
      if v.running?
        row.verb("fuzz.stop", "Stop")
      else
        row.verb("fuzz.run", "Run")
      end
      row.arrows("Fold", horizontal: true) if v.selected_group_line
      row.verb("fuzz.matched", "Matched", :secondary)
      row.verb("fuzz.dist", "Dist", :secondary)
      row.verb("fuzz.save-results", "Save", :secondary) if v.results_saveable?
      row.menu_route("fuzz.sort", "Sort", :extra)
      row.menu_route("fuzz.group", "Shapes", :extra)
      row.menu_exit("Strip")
    end

    # Read the same discriminator as the form. Moving one line changes
    # what Enter means without changing focus or the mode badge.
    private def config_hints(row : HintRow, kind : Symbol) : Nil
      case kind
      when :set  then row.enter("Edit set")
      when :add  then row.enter("Add")
      when :mode then row.add(ConsoleGlyphs.ascii? ? "Right/Enter" : "→/Enter", "Next mode", compact: "→")
      when :together
        row.direction("right", "Next size")
        row.enter("Type a size")
      else row.enter("Advanced")
      end
      row.verb("fuzz.run", "Run")
      row.verb("fuzz.list-paste", "List", :secondary) if kind == :add
      row.direction("left", "Template", :secondary) if kind.in?(:mode, :together)
      row.arrows("Row")
      row.add("Del", "Remove", :secondary) if kind == :set
      row.alternatives("fuzz.set-up", "fuzz.set-down", "Reorder", :extra) if kind == :set && set_movable?
      row.tab("Pane", :secondary)
      row.menu_exit("Strip")
    end

    # Resolve fallback routes against the pane that owns the keys. An
    # insert field consumes Space and cannot open the command menu.
    private def render_session(view, screen, body, focused) : Nil
      menu = nil
      if focused && !body_takes_text? && !view.chain_pane_active? && (ctx = @host.as?(Verb::ExecContext))
        here = ActionContext.capture(@host.session.registry, detail: false, focus: :body,
          scope: command_scope, pane_section: command_section)
        menu = Shortcut::Menu.new(here, ctx)
      end
      view.render(screen, body, focused, menu: menu)
    end

    # --- input ---
    # Returns false when the key should fall through to the shell keymap (rebindable
    # verbs + Global breath). READ panes own structure; command letters defer.
    def handle_body_key(ev : Termisu::Event::Key) : Bool
      v = current_view
      if v.nil?
        # ↑ AND esc, both to the tab bar. `handle_escape` below answers escape once a session
        # exists, so the empty tab was the one state where it did not — and deferring it (as
        # this arm used to, on the strength of a comment naming esc) reaches nothing:
        # `Runner#resolve_verb_id` walks Editor → Fuzzer → Global, and the escape that would
        # have caught it is `body.to-menu` in `Verb::Scope::Body`, which is on no tab's chain.
        # The empty pane's own footer says `↹/esc tabs`, so the key was advertised and dead.
        if nav_up?(ev) || ev.key.escape? # `k` only BARE — see TabController#nav_up?
          @host.request_focus(:menu)
          return true
        end
        # No session yet: defer other keys to the central handler (^P palette, …).
        return false
      end
      c = ev.char || ev.key.to_char
      return true if dispatch_chord(chord_action(ev, c), v, c, ev)
      # ⌥/⌃ + ←/→/Home/End/⌫ are EDITOR motion (word step, buffer jump, word delete), not
      # command chords — see `RepeaterController#handle_body_key` for why routing them past
      # the defer cannot shadow a binding (no bindable chord is an arrow).
      return handle_pane_key(ev, v) if editing_motion?(ev) && v.focus == :template
      # An unconsumed ctrl/alt chord (^R run, ^X stop, ^A automark, …) defers to the
      # central keymap so it's rebindable.
      return false if (ev.ctrl? || ev.alt?) && !ev.key.escape?
      return true.tap { handle_escape(v, ev) } if ev.key.escape?
      handle_pane_key(ev, v)
    end

    # --- mouse drag + double-click (see TabController#supports_drag?) ---
    # Motion with the button held — the two TEXT panes only. The RESULTS list selects rows, and
    # a drag across rows would just be a fast repeated select. No save/focus side effects: the
    # press that began the drag already did those.
    #
    # The RESULT detail is that second text pane: it has a caret, a painted selection band, a
    # ⇧arrow grow and a `y`, and both arms here used to bail unless the TEMPLATE was focused —
    # so the pointer was the one route into it that did nothing.
    def handle_drag(rect : Rect, mx : Int32, my : Int32) : Nil
      return unless v = current_view
      body = body_rect_below_filter(rect)
      case v.focus
      when :template then v.template_drag_to_cursor(body, mx, my)
      when :detail   then v.detail_click_to_cursor(body, mx, my, selecting: true)
        # The TARGET row is the third text pane: a single-line READ field with a caret, an
        # anchor and a painted band (LineFieldRead). It had ⇧←/→ and no pointer route at all.
      when :target then v.target_drag_to_cursor(body, mx, my)
      end
    end

    def handle_double_click(rect : Rect, mx : Int32, my : Int32) : Bool
      return false unless v = current_view
      body = body_rect_below_filter(rect)
      case v.focus
      when :template
        return false if v.template_chrome_hit(body, mx, my) # a border badge is a button, not text
        v.template_select_word(body, mx, my)
      when :detail
        return false if v.detail_chip_at(body, mx, my) # a pane chip is a button, not text
        v.detail_select_word(body, mx, my)
      when :target
        v.target_select_word
      else false
      end
    end

    # --- bracketed paste, in bulk (see TabController#accepts_bulk_paste?) ---
    # The TEMPLATE editor in INSERT mode only; the content-level refusal (a `§`/`¦` in the
    # clipboard, whose per-character marker guard a bulk splice cannot express) is
    # `FuzzerView#template_paste`'s, and the Runner replays the paste when it fires.
    def accepts_bulk_paste? : Bool
      v = current_view
      return false unless v
      v.template_text_editing? && !v.chain_pane_active?
    end

    def paste_text(text : String) : Bool
      return false unless accepts_bulk_paste?
      current_view.try(&.template_paste(text)) || false
    end

    # Run the action a chord mapped to; false when it was not a chord (fall through).
    private def dispatch_chord(action : Symbol?, v : FuzzerView, c : Char?, ev : Termisu::Event::Key) : Bool
      case action
      when :line_edit then edit_target(ev, v)
      when :palette   then save_current; @host.open_palette
      when :close     then request_close
      when :undo
        # Only the TEMPLATE pane has a text buffer; anywhere else ^Z is not ours, so it falls
        # through to the keymap rather than being silently swallowed.
        return false unless v.focus == :template
        v.chain_pane_active? ? v.handle_chain_pane_key(ev) : v.template_undo
      when :config then v.focus_config
      when :switch then switch_subtab(c)
      else              return false
      end
      true
    end

    # The ctrl-chord (or digit sub-tab switch) this key maps to, else nil. run/stop/automark
    # are NOT here — they're keymap-driven verbs (rebindable) and fall through. Neither are
    # ^K/^T any more: claiming them here meant the two most-used marker actions never reached
    # the registry, so they were absent from the space menu and could not be rebound, while
    # their four siblings were `fuzz.*` verbs. See `fuzz.mark-word` / `fuzz.insert-marker`.
    private def chord_action(ev : Termisu::Event::Key, c : Char?) : Symbol?
      # The TARGET/SNI field being typed into takes ^A/^E/^U/^W ahead of the chords on those
      # letters (auto-mark, pretty, close), like every other bar (#1379, LineEdit.action).
      return :line_edit if LineEdit.action(ev) && line_field_editing?
      return nil unless ev.ctrl?
      key = ev.key
      case
      when key.lower_p?         then :palette
      when key.lower_w?         then :close
      when key.lower_o?         then :config
      when undo_chord?(ev)      then :undo
      when c && '1' <= c <= '9' then :switch
      end
    end

    # ^Z, and ^⇧Z too in the CHAIN pane; the template's redo is the keymap's (`editor.redo`).
    private def undo_chord?(ev : Termisu::Event::Key) : Bool
      step = LineEdit.history_action(ev)
      step == :undo || (step == :redo && !!current_view.try(&.chain_pane_active?))
    end

    private def handle_escape(v : FuzzerView, ev : Termisu::Event::Key) : Nil
      # Esc in the CHAIN pane: the pane first (an open converter list closes), else cancel + back
      # (^Q again saves). Discarding straight away threw the chain out with the list.
      return v.handle_chain_pane_key(ev) if v.chain_pane_active?
      if v.focus == :template && v.template_insert?
        v.exit_template_insert!
      elsif v.focus == :target && v.editing_sni?
        v.exit_sni_field # leave the SNI field, back to the URL (value kept)
      elsif v.focus == :target && v.target_insert?
        v.exit_target_insert!
      elsif v.focus == :detail
        v.focus_pane(:results)
      else
        @host.request_focus(:subtabs)
      end
    end

    # ^Q: focus the CHAIN pane for the marker under the template cursor (again = save + back).
    def fuzz_focus_chain_pane : Nil
      return unless view = current_view
      if view.chain_pane_active?
        view.commit_chain_pane
        # A refused save already said so; "chain saved" would paint over it.
        @host.status("chain saved") if save_current
      else
        msg = view.focus_chain_pane
        @host.status(msg) if msg
      end
    end

    # ^L / "Add a List payload set": open the Set overlay pre-seeded to the List type,
    # a newline-native editor (one value per line, paste splits automatically).
    def fuzz_list_paste : Nil
      return unless current_view
      @list_requested = true
      @host.open_fuzz_set_editor(nil)
    end

    # The type a NEW payload-set card opens on, and the preset when that type is Preset: the
    # last set added in this project session, or List for `fuzz_list_paste` and a first set.
    def new_set_kind : {Symbol, String?}
      listed, @list_requested = @list_requested, false
      return {:list, nil} if listed
      (last = @last_new_set) ? {last.kind, last.kind == :preset ? last.value : nil} : {:list, nil}
    end

    def fuzz_pretty_template : Nil
      return unless view = current_view
      if err = view.pretty_print_template
        @host.status(err)
      else
        @host.status("pretty-printed template request body")
      end
    end

    # Flip the run between HTTP/1.1 and HTTP/2, overriding the seed flow's protocol so the
    # next run dials the other engine (Engine vs H2Engine).
    def fuzz_toggle_http2 : Nil
      return unless view = current_view
      view.toggle_http2
      @host.status(transport_status(view))
    end

    # Protocol… → HTTP/3 (#825): the run goes out over HTTP/3, or back over HTTP/1.1; HTTP/2 is
    # turned off on the way in. No chord, as on the Repeater. A build without QUIC refuses with
    # the reason; an http:// target is allowed (it may be edited next) and the status says so.
    # A WebSocket frame script is refused by the run itself (`Fuzz::WsError`), whose sentence
    # names RFC 9220, because the frames live in the run's sources, not in this view.
    def fuzz_toggle_http3 : Nil
      return unless view = current_view
      if !view.http3? && (why = Proxy::Quic.unavailable_reason)
        @host.status(Fmt.h3_refusal(why))
        return
      end
      view.toggle_http3
      scheme = Repeater::FlowRequest.parse_target(Env.expand(view.target))[0]
      @host.status(transport_status(view) + RepeaterController.h3_target_note(view.http3?, scheme))
    end

    private def transport_status(view : FuzzerView) : String
      "transport: " + (view.http3? ? "HTTP/3 (h3)" : (view.http2? ? "HTTP/2 (h2)" : "HTTP/1.1"))
    end

    # The Runner calls these when an overlay applies (esc / ↵-on-last-field), with the view the
    # card was opened on. Reconcile keeps running under the modal, so a peer closing that session
    # re-anchors `current_view` on a neighbour: writing there replaced ITS set or rewrote ITS
    # Advanced knobs. (A running sweep reads its own `Config` copy, `Fuzz::Plan.build`.)
    def apply_fuzz_set(v : FuzzerView, edit_index : Int32?, spec : SetSpec?) : Nil
      return unless tab = tab_for_edit(v)
      # An empty list, a blank path or bytes that do not parse build no set. The card closed
      # the same way as on an apply, so say which it was.
      unless spec
        return @host.status(edit_index ? "payload set unchanged: the card had nothing to apply" : "no payload set added: the card had nothing to apply")
      end
      v.apply_set(edit_index, spec)
      @last_new_set = spec if edit_index.nil?
      Settings.record_recent_wordlist(spec.value) if spec && spec.kind == :file
      save_tab(tab)
    end

    def apply_fuzz_advanced(v : FuzzerView, snap : AdvancedSnapshot) : Nil
      return unless tab = tab_for_edit(v)
      return @host.status("fuzz running — #{shortcut_label("fuzz.stop")} to stop before editing Advanced", :busy) if v.running?
      v.apply_advanced(snap)
      save_tab(tab)
    end

    private def tab_for_edit(v : FuzzerView) : FuzzerTab?
      tab = @sessions.find(&.view.same?(v))
      @host.status("that fuzz session was closed — nothing applied") unless tab
      tab
    end

    private def printable(ev : Termisu::Event::Key) : Char?
      return nil if ev.ctrl? || ev.alt?
      ev.char || ev.key.to_char
    end

    # PgUp/PgDn/Home/End over RESULTS go to the Runner's page/jump route (`body_scroll`),
    # declined by name because `handle_results` ends in `true`. TARGET, TEMPLATE and DETAIL
    # keep them: there they are the field's, editor's and read pane's own motions (#1443).
    private def handle_pane_key(ev : Termisu::Event::Key, v : FuzzerView) : Bool
      case v.focus
      when :target   then edit_target(ev, v)
      when :template then edit_template(ev, v)
      when :config   then edit_config(ev, v)
      when :results  then page_nav_key?(ev.key) ? false : handle_results(ev, v)
      when :detail   then handle_detail(ev, v)
      else                true
      end
    end

    private def edit_target(ev : Termisu::Event::Key, v : FuzzerView) : Bool
      if v.editing_sni?
        edit_sni(ev, v)
        return true
      end
      return handle_target_read(ev, v) unless v.target_insert?
      key = ev.key
      case
      when key.enter?, key.down? then v.pane_advance(1)
      when key.up?               then v.exit_target_insert!; @host.request_focus(subtab_strip_shown? ? :subtabs : :menu)
      else                            edit_target_common(ev, v)
      end
      true
    end

    # The SNI override sub-field: same single-line editing (the view's target mutators
    # self-route to it while editing_sni?), but ↵/↑ return to the URL row rather than
    # advancing panes, and ↓ still drops into the TEMPLATE pane below. Mirrors
    # `RepeaterController#edit_repeater_sni`.
    private def edit_sni(ev : Termisu::Event::Key, v : FuzzerView) : Nil
      key = ev.key
      case
      when key.enter?, key.up? then v.exit_sni_field
      when key.down?           then v.pane_advance(1)
      else                          edit_target_common(ev, v)
      end
    end

    private def handle_target_read(ev : Termisu::Event::Key, v : FuzzerView) : Bool
      return true.tap { @host.open_space_menu } if ev.key.space? && !ev.ctrl? && !ev.alt?
      key = ev.key
      c = ev.char || key.to_char
      selecting = ev.shift?
      case
      when key.enter? then return false # editor.insert-enter
      when nav_up?(ev)    then @host.request_focus(subtab_strip_shown? ? :subtabs : :menu)
      when nav_down?(ev)  then v.pane_advance(1)
      when nav_left?(ev)  then v.target_read_move(-1, selecting: selecting)
      when nav_right?(ev) then v.target_read_move(1, selecting: selecting)
      when key.home?      then v.target_home(selecting)
      when key.end?       then v.target_end(selecting)
      when c && !ev.ctrl? && !ev.alt? && !c.control?
        return false # i INSERT, x select-line, y copy, Global breath → keymap
      end
      true
    end

    private def edit_target_common(ev : Termisu::Event::Key, v : FuzzerView) : Nil
      key = ev.key
      case
      when act = LineEdit.action(ev) then v.target_line_edit(act) # ^A/^E/^U/^W, word motion, Home/End/Delete
      when key.backspace?            then v.target_backspace
      when key.left?                 then v.target_move(-1)
      when key.right?                then v.target_move(1)
      else
        LineEdit.typed_char(ev).try { |ch| v.target_insert(ch) }
      end
    end

    private def edit_template(ev : Termisu::Event::Key, v : FuzzerView) : Bool
      if v.chain_pane_active?
        v.handle_chain_pane_key(ev)
        return true
      end
      return handle_template_read(ev, v) unless v.template_insert?
      key = ev.key
      # ⇧arrow extends the INSERT selection, a plain arrow collapses it — parity with the
      # Repeater's request editor, which routes the identical `selecting:` flag into the same
      # `TextArea#move`. ⇧↑ deliberately skips the `template_at_top?` pane-pop for the reason
      # the Repeater's does: leaving the pane mid-extend abandons a selection still being built.
      case
      when key.enter?       then v.template_newline
      when word_delete?(ev) then template_word_delete(v)
      when key.backspace?   then template_delete_key(v, backward: true)
      when word_step?(ev)   then v.template_word_move(key.left? ? -1 : 1, selecting: ev.shift?)
      when key.up?          then ev.shift? ? v.template_move(-1, 0, selecting: true) : template_up(v)
      when key.down?        then v.template_move(1, 0, selecting: ev.shift?)
      when key.left?        then v.template_move(0, -1, selecting: ev.shift?)
      when key.right?       then v.template_move(0, 1, selecting: ev.shift?)
      when key.page_up?     then v.template_page(-1, selecting: ev.shift?)
      when key.page_down?   then v.template_page(1, selecting: ev.shift?)
      when key.home?        then buffer_jump?(ev) ? v.template_buffer_start(ev.shift?) : v.template_home(ev.shift?)
      when key.end?         then buffer_jump?(ev) ? v.template_buffer_end(ev.shift?) : v.template_end(ev.shift?)
      when key.delete?      then template_delete_key(v, backward: false)
      else
        printable(ev).try do |ch|
          v.template_insert(ch)
          report_replaced(v.template_last_replaced) # a printable over a selection REPLACES it
        end
      end
      true
    end

    # ⌫ / Del in the TEMPLATE editor. A SELECTION outranks the marker-delimiter confirm, the
    # order `RepeaterController#edit_repeater_delete` argues at length: the guard inspects the
    # ONE character beside the caret, so a caret parked past a closing `§` raises "remove
    # marker §N" for a marker the selection need not touch — and the confirm SKIPS the delete,
    # leaving the selected text in place while an unrelated marker is stripped on accept.
    private def template_delete_key(v : FuzzerView, backward : Bool) : Nil
      unless v.template_insert_selection?
        span = backward ? v.marker_break_on_backspace : v.marker_break_on_delete
        return if guard_marker_delete(v, span)
      end
      backward ? v.template_backspace : v.template_delete
    end

    # ⌥⌫ / ⌃⌫ — delete the word behind the caret. Mirrors the Repeater's, marker guard and
    # all (a word delete can swallow a `§` delimiter just as a single ⌫ can).
    private def template_word_delete(v : FuzzerView) : Nil
      unless v.template_insert_selection?
        return if guard_marker_delete(v, v.marker_break_on_backspace)
      end
      v.template_delete_word
    end

    # A modified Home/End jumps the BUFFER (a modified ←/→ is `word_step?`'s WORD step). ⌥ is
    # the macOS spelling and ⌃ the one everywhere else — accept both, as the Repeater does.

    private def buffer_jump?(ev : Termisu::Event::Key) : Bool
      ev.ctrl? || ev.alt?
    end

    # Every modified key the TEMPLATE editor owns rather than the keymap — see `handle_body_key`.

    private def handle_template_read(ev : Termisu::Event::Key, v : FuzzerView) : Bool
      return true.tap { @host.open_space_menu } if ev.key.space? && !ev.ctrl? && !ev.alt?
      key = ev.key
      c = ev.char || key.to_char
      selecting = ev.shift?
      growing = selecting || editor_line_held? # vertical arms only: see RepeaterController
      case
      when key.enter? then return false # editor.insert-enter
      when nav_up?(ev)              then template_up(v, growing)
      when nav_down?(ev)            then v.template_read_move(1, 0, selecting: selecting)
      when editor_read_sideways(ev) then nil # ←/→ h/l, ⌥ by word
      when key.page_up?             then v.template_read_page(-1, selecting: selecting)
      when key.page_down?           then v.template_read_page(1, selecting: selecting)
      when key.home?, key.end?      then v.template_read_motion_key(ev) # ⌃/⌥ jump the buffer
      when c && !ev.ctrl? && !ev.alt? && !c.control?
        return false # i INSERT, x/y + Global breath → keymap
      end
      true
    end

    private def template_up(v : FuzzerView, selecting : Bool = false) : Nil
      if v.template_at_top? && !selecting
        v.pane_advance(-1)
      elsif v.template_insert?
        v.template_move(-1, 0)
      else
        v.template_read_move(-1, 0, selecting: selecting)
      end
    end

    # The CONFIG summary is a calm single-axis row list — no text entry (that drills into
    # the Set / Advanced overlays). TEMPLATE sits directly to CONFIG's left, so LEFT
    # focuses it (mirrors Shift-Tab) rather than adjusting a row — RIGHT still cycles
    # Mode and Together forward, and Enter (activate_config_row) reaches every row's editor,
    # including a forward-only re-cycle of Mode (cycle_mode_forward): with only 4
    # modes, forward-only cycling still reaches every value, it just costs up to 3
    # extra presses instead of a reverse step.
    private def edit_config(ev : Termisu::Event::Key, v : FuzzerView) : Bool
      key = ev.key
      case
      # CONFIG is a row list, not a text field, so j/k navigate here (like RESULTS and
      # the Miner summary) — without this, `k` off the RESULTS top dead-ends in CONFIG.
      when key.up?, key.lower_k?       then config_up(v)
      when key.down?, key.lower_j?     then v.form_move(1)
      when key.left?                   then v.focus_pane(:template)
      when key.right?                  then v.form_adjust(1)
      when key.enter?                  then activate_config_row(v)
      when key.delete?, key.backspace? then v.form_delete
      when (c = ev.char || key.to_char) && !ev.ctrl? && !ev.alt? && !c.control?
        return false # Shift-E save and other Fuzzer keymap verbs
      end
      true
    end

    # ↵ on a config row: drill into its overlay or prompt, or cycle Mode. (Run is no
    # longer a config row — it's the TEMPLATE border's ^R:RUN badge / the rebindable ^R verb.)
    private def activate_config_row(v : FuzzerView) : Nil
      case v.config_row
      when :set      then @host.open_fuzz_set_editor(v.current_set_index)
      when :add      then @host.open_fuzz_set_editor(nil)
      when :mode     then v.cycle_mode_forward
      when :together then @host.open_fuzz_together_prompt
      when :advanced then @host.open_fuzz_advanced_editor
      end
    end

    # The CONFIG cursor is on a payload set — what the reorder keys act on.
    def set_selected? : Bool
      current_view.try { |v| v.focus == :config && !v.current_set_index.nil? } || false
    end

    private def set_movable? : Bool
      set_selected? && (current_view.try(&.set_specs.size) || 0) > 1
    end

    def fuzz_move_set(dir : Int32) : Nil
      current_view.try(&.move_set(dir))
    end

    private def config_up(v : FuzzerView) : Nil
      v.config_at_top? ? v.pane_advance(-1) : v.form_move(-1)
    end

    private def handle_results(ev : Termisu::Event::Key, v : FuzzerView) : Bool
      return true.tap { @host.open_space_menu } if ev.key.space? && !ev.ctrl? && !ev.alt?
      key = ev.key
      case
      when key.enter?              then v.open_detail
      when key.up?, key.lower_k?   then v.results_at_top? ? v.pane_advance(-1) : v.results_move(-1)
      when key.down?, key.lower_j? then v.results_move(1)
        # Grouped by shape (#1351): → opens the selected cluster, ← folds it (from a member too).
      when key.right? then v.fold_group(true)
      when key.left?  then v.fold_group(false)
        # `m` matched / `v` dist are verbs — they fall through to the keymap. `o` is NOT one:
        # `fuzz.sort` is menu-only, so `o` falls through to "nothing bound here" and the
        # footer sends the hand to `space` instead.
      when (c = ev.char || key.to_char) && !ev.ctrl? && !ev.alt? && !c.control?
        return false # Global breath
      end
      true
    end

    # ⇧←/→ used to H-SCROLL this pane. It soft-wraps now, so there is nothing off to the side to
    # pan to, and the chord goes to the CHARACTER selection instead — which this pane had no way
    # to make at all, plain ←/→ being spoken for by the pane chain. ⇧↑/⇧↓ already selected.
    private def handle_detail(ev : Termisu::Event::Key, v : FuzzerView) : Bool
      return true.tap { @host.open_space_menu } if ev.key.space? && !ev.ctrl? && !ev.alt?
      key = ev.key
      selecting = ev.shift?
      # Home / End / PgUp / PgDn, ⇧ extending. Must come BEFORE the printable-char
      # fall-through below, and cannot be left to the Runner: this tab's `body_scroll`
      # answers over RESULTS only, so for DETAIL `page_nav_delta` → `body_scroll` returns
      # false, and the trailing `true` here used to swallow all four keys.
      return true if v.detail_motion_key(ev)
      case
      when key.up?, key.lower_k?
        v.detail_cursor_at_top? ? v.focus_pane(:results) : v.detail_move(-1, 0, selecting: selecting)
      when key.down?, key.lower_j? then v.detail_move(1, 0, selecting: selecting)
      when key.left?               then selecting ? v.detail_move(0, -1, selecting: true) : v.detail_step_pane(-1)
      when key.right?              then selecting ? v.detail_move(0, 1, selecting: true) : v.detail_step_pane(1)
      when (c = ev.char || key.to_char) && !ev.ctrl? && !ev.alt? && !c.control?
        # `}` / `{`: the next / previous result, read in place. Punctuation the tab binds
        # nowhere else, as the Issues detail uses the pair; a letter here would be one the
        # space menu or the sub-tab strip already means something else by.
        return false unless c == '}' || c == '{' # x/y + Global breath → keymap
        v.detail_step_result(c == '}' ? 1 : -1).try { |msg| @host.status(msg) }
      end
      true
    end

    def handle_click(rect : Rect, mx : Int32, my : Int32) : Bool
      body = body_rect_below_filter(rect)
      return true unless v = current_view
      # The RESULTS gauge on the card hairline — `results_row_at` requires the pane rect,
      # which excludes that column.
      if row = v.results_gauge_row(body, mx, my)
        save_current
        @host.focus_body
        v.focus_pane(:results)
        v.select_result_row(row)
        return true
      end
      # RESULTS border badges (DIST / MATCH / sort) before row select.
      if chip = v.results_chrome_hit(body, mx, my)
        save_current
        @host.focus_body
        v.focus_pane(:results)
        case chip
        when :dist  then @host.status(v.toggle_dist)
        when :match then @host.status(v.toggle_matched_only)
        when :sort  then @host.status(v.cycle_sort)
        end
        return true
      end
      # TEMPLATE border chrome (^R:RUN / PRETTY / NOR·INS) and TARGET NOR/INS.
      if chip = v.template_chrome_hit(body, mx, my)
        save_current
        @host.focus_body
        v.focus_pane(:template)
        case chip
        when :run    then fuzz_run
        when :pretty then fuzz_pretty_template
        when :mode
          if v.template_insert?
            v.exit_template_insert!
          else
            v.enter_template_insert!
          end
        end
        return true
      end
      if v.target_chrome_hit(body, mx, my) == :mode
        save_current
        @host.focus_body
        v.focus_pane(:target)
        if v.target_insert?
          v.exit_target_insert!
        else
          v.enter_target_insert!
        end
        return true
      end
      return true unless pane = v.pane_at(body, mx, my)
      save_current
      @host.focus_body
      if pane == :results
        click_results(v, body, mx, my)
      else
        v.focus_pane(pane)
        case pane
        when :template
          v.template_click_to_cursor(body, mx, my)
        when :target
          v.target_click_to_cursor(body, mx, my)
        when :detail
          # The chip strip on the card's top border first (it selects a section, it does not
          # place a caret) — then the text, which had no click arm here at all.
          if chip = v.detail_chip_at(body, mx, my)
            v.show_detail_pane(chip)
          else
            v.detail_click_to_cursor(body, mx, my)
          end
        end
      end
      true
    end

    # PgUp/PgDn/Home/End over RESULTS. `results_move` clamps the Runner's ±JUMP_ROWS over the
    # list as drawn, so grouped by shape (#1351) End lands on the last visible line, never in a
    # folded cluster. Any other pane is not this route's: DETAIL claims the keys in
    # `handle_detail`, the editors in their own handlers.
    def body_scroll(delta : Int32) : Bool
      v = current_view
      return false unless v && v.focus == :results
      v.results_move(delta)
      true
    end

    def page_rows : Int32?
      v = current_view
      v.results_page_rows if v && v.focus == :results
    end

    private def wheel_pane(v : FuzzerView, pane : Symbol, step : Int32) : Nil
      case pane
      when :results  then v.results_move(step)
      when :detail   then v.detail_scroll_view(step)
      when :template then v.template_scroll_view(step)
      end
    end

    def set_preedit(text : String) : Bool
      current_view.try do |v|
        next unless v.pane_insert?(v.focus)
        v.set_preedit(text)
      end
      true
    end

    # `y`: on RESULTS the selected row as one line; every other pane as the Repeater's copies.
    def copy_all : Nil
      v = current_view
      return copy_text(v.result_copy_text, "result") if v && v.focus == :results
      super
    end

    def fuzzer_read_mode? : Bool
      v = current_view
      return false unless v
      case v.focus
      when :template then !v.pane_insert?(:template)
      when :target   then !v.pane_insert?(:target)
      when :detail   then true
      when :results  then true
      else                false
      end
    end

    # --- editor $ENV autocomplete + tab-as-text (template pane in insert mode) ---
    # The CHAIN sub-pane owns Tab while it's focused (like a text editor), so ↹ accepts its
    # converter suggestion (parity with ↵) instead of the focus ring stealing Tab to switch
    # panes. Its own converter popup handles ↑/↓/↵/Esc via handle_chain_pane_key already.
    def editor_completing? : Bool
      v = current_view
      return false unless v
      return false if v.chain_pane_active? # CHAIN popup is routed via editor_captures_tab?/handle_editor_tab
      v.template_env_completing?
    end

    def handle_editor_complete_key(ev : Termisu::Event::Key) : Bool
      current_view.try(&.handle_template_env_complete_key(ev)) || false
    end

    def line_field_editing? : Bool
      (v = current_view) ? v.focus == :target && v.pane_insert?(:target) : false
    end

    def editor_captures_tab? : Bool
      v = current_view
      return false unless v
      v.chain_pane_active? || v.template_text_editing?
    end

    def handle_editor_tab(ev : Termisu::Event::Key) : Bool
      v = current_view
      return false unless v
      if v.chain_pane_active?
        v.handle_chain_pane_key(ev) # popup open → accept the suggestion (like ↵); closed → commit + leave
        return true
      end
      return false unless v.template_text_editing?
      v.template_tab_insert
      true
    end

    def insert_key_refusal : String?
      return nil unless (v = current_view) && (v.focus == :results || v.focus == :detail)
      keys("results are read-only — {editor.insert} edits the TEMPLATE (↹ up); intercept toggles from the tab bar")
    end

    # --- Verb::Scope::Editor — the TEMPLATE and TARGET panes ---
    def editor_pane? : Bool
      return false unless v = current_view
      v.focus == :template || v.focus == :target
    end

    def editor_enter_insert : Bool
      return false unless v = current_view
      case v.focus
      when :template then v.enter_template_insert!
      when :target   then v.enter_target_insert!
      else                return false
      end
      true
    end

    def editor_append_insert : Bool
      return false unless v = current_view
      case v.focus
      when :template
        v.template_read_move(0, 1)
        v.enter_template_insert!(1)
        true
      when :target
        v.target_read_move(1)
        editor_enter_insert
      else false
      end
    end

    def editor_exit_insert : Bool
      return false unless v = current_view
      case v.focus
      when :template then v.exit_template_insert!
      when :target   then v.exit_target_insert!
      else                return false
      end
      true
    end

    # Template only: the target is a one-line field, with nothing to encode in place.
    def selection_edit : SelectionEdit?
      current_view.try(&.selection_edit)
    end

    def editor_undo(redo : Bool = false) : Bool
      return false unless v = current_view
      case v.focus
      when :template then v.template_undo(redo)
      when :target   then v.target_undo(redo)
      else                false
      end
    end

    def editor_to_top : Bool
      editor_template_edge(-1)
    end

    def editor_to_bottom : Bool
      editor_template_edge(1)
    end

    private def editor_template_edge(dir : Int32) : Bool
      return false unless (v = current_view) && v.focus == :template
      v.template_read_to_edge(dir)
      true
    end

    # --- sub-tab nav (filter-aware: ←/→ skip hidden chips; ^1-9 escapes the filter) ---
    private def select_subtab(idx : Int32, *, save : Bool = true) : Nil
      return unless 0 <= idx < @sessions.size
      save_current if save
      @current_idx = idx
      auto_load_current_saved_run
    end

    def move_subtab(dir : Int32) : Nil
      if t = step_visible(@current_idx, dir)
        select_subtab(t)
      end
    end

    def jump_subtab(idx : Int32) : Nil
      return unless 0 <= idx < @sessions.size
      clear_subtab_filter if (h = subtab_hidden) && h.includes?(idx)
      return if idx == @current_idx
      select_subtab(idx)
    end

    # --- rename: `SeededToolTabs#apply_rename` persists through this hook ---
    # Its own UPDATE, separate from save_current, so the rename lands even when the session is
    # otherwise clean. Blank clears the custom label (the chip reverts to the template summary).
    private def save_session_name(id : Int64, name : String?) : Bool
      @host.session.store.set_fuzz_session_name(id, name)
    end

    # --- async (run loop) ---
    def drain_events : Bool
      drain(runs: @probe_rows.empty?)
    end

    # How long one tick scans a sweep's rows for Probe. Large pages that differ take a millisecond
    # and more each, and 512 of them in a tick held every key for 0.7 s.
    PROBE_SLICE = 25.milliseconds

    # A tick with rows left to scan takes no more of them (`runs: false`), so the run waits for
    # the scan and not the operator.
    private def drain(*, runs : Bool) : Bool
      applied = !@probe_rows.empty?
      n = 0
      while n < DRAIN_CAP
        # Save/load completion is rare and operator-visible; take it before another burst of
        # result rows so a fast run cannot starve a finished database operation indefinitely.
        if io_event = poll(@fuzz_io_events)
          n += 1
          apply_io_event(io_event)
          applied = true
        elsif runs && (pair = poll(@fuzz_events))
          n += 1
          v, ev = pair
          @run_feed.taken(ev.result.held_bytes) if ev.is_a?(Fuzz::ResultEvent)
          next unless @sessions.any?(&.view.same?(v)) # session closed mid-run → drop
          apply_event(v, ev)
          applied = true
        else
          break
        end
      end
      probe_scan_rows
      applied | apply_run_progress | note_next_run_edits
    end

    private def apply_run_progress : Bool
      return false if @run_progress.empty?
      @run_progress.each { |v, p| apply_progress(v, p) if @sessions.any?(&.view.same?(v)) }
      @run_progress.clear
      true
    end

    private def apply_progress(v : FuzzerView, p : Fuzz::Progress) : Nil
      v.apply_progress(p)
      # Fuzz totals are Int64 and can exceed Int32::MAX (cluster-bomb / brute / huge
      # ranges); Jobs.progress takes Int32, and Int64#to_i is checked (raises
      # OverflowError on the run-loop fiber). Clamp to the Int32 ceiling for display.
      @host.jobs.progress(v.job_id,
        p.sent.clamp(0_i64, Int32::MAX.to_i64).to_i32,
        p.total.try(&.clamp(0_i64, Int32::MAX.to_i64).to_i32),
        v.hit_label)
    end

    # Polled per tick, not raised by each edit site: an edit mid-run only reaches the NEXT run
    # (see `FuzzerView#edited_since_run_start?`), so the first one of a run says so, once.
    private def note_next_run_edits : Bool
      return false unless @sessions.any?(&.view.take_next_run_notice)
      @host.status("edits apply to the next run — this run keeps its start config")
      true
    end

    private def apply_io_event(event : IoEvent) : Nil
      case event
      when SaveDone  then apply_save_done(event)
      when LoadDone  then apply_load_done(event)
      when SpoolLost then apply_spool_lost(event)
      end
    end

    # The archive died mid-sweep. The run itself is untouched — this only says ⇧E is gone,
    # while it can still be acted on rather than only mourned.
    private def apply_spool_lost(event : SpoolLost) : Nil
      return unless @sessions.any?(&.view.same?(event.view))
      return unless event.view.run_generation == event.generation
      @host.status("complete fuzz archive unavailable — #{event.reason}")
    end

    private def apply_save_done(event : SaveDone) : Nil
      ok = event.error.nil?
      @host.jobs.finish(event.job_id, ok ? :done : :error,
        ok ? "saved run ##{event.run_id}" : (event.error || "save failed"))
      return unless @sessions.any?(&.view.same?(event.view))
      return unless event.view.run_generation == event.generation

      failed_id = !ok && event.run_id > 0 ? event.run_id : nil
      event.view.finish_results_save(ok ? event.run_id : nil, failed_id)
      if ok
        if spool_run = @spool_runs.delete(event.view)
          @spool.delete(spool_run)
        end
        @host.status("saved #{event.written} fuzz results as run ##{event.run_id}")
      else
        @host.status("fuzz results NOT saved: #{event.error || "project write failed"}", :error)
      end
    end

    private def apply_load_done(event : LoadDone) : Nil
      entered = @auto_load_panes.delete(event.session_id) if event.automatic
      ok = event.error.nil? && !event.run.nil?
      @host.jobs.finish(event.job_id, ok ? :done : :error,
        ok ? "#{event.window.rows.size} results" : (event.error || "load failed"))
      # A failed automatic read is retryable on the next navigation. The id stays claimed
      # while work is in flight, so repeated navigation cannot launch duplicate readers.
      @auto_load_considered.delete(event.session_id) if event.automatic && !ok
      return unless @sessions.any?(&.view.same?(event.view))
      return unless event.view.run_generation == event.generation
      if run = event.run
        if old = @spool_runs.delete(event.view)
          @spool.delete(old)
        end
        event.view.load_saved_run(run, event.window, event.clusters, focus: entered.nil? || untouched?(event.view, entered))
        # A successful automatic restore stays quiet: it runs at boot under whatever tab is
        # showing, and on a sub-tab's first selection, and either way the RESULTS border says
        # `saved #N`. A load the operator asked for speaks, and so does a failure, wherever.
        return if event.automatic
        # Off the VIEW, not the handover window: this sentence claims what the pane is
        # showing, so it has to be counted where the pane reads.
        shown_rows = event.view.retained_result_count
        shown = shown_rows.to_i64 < run.sent ? " · showing #{shown_rows}" : ""
        stop = FuzzerView.stop_chip(run.stop_idx)
        @host.status("loaded fuzz run ##{run.id} · #{run.status}#{stop} · #{run.mode} · " \
                     "#{run.sent} results#{shown} · #{run.target}")
      else
        event.view.fail_result_load
        @host.status(event.error || "could not load saved fuzz run")
      end
    end

    private def apply_event(v : FuzzerView, ev : Fuzz::Event) : Nil
      case ev
      when Fuzz::ProgressEvent
        apply_progress(v, ev.progress)
      when Fuzz::ResultEvent
        v.append_result(ev.result)
        probe_scan_fuzz_result(ev.result, v)
      when Fuzz::DoneEvent
        # The terminal progress is the only one carrying the run's FINAL wire count, so it
        # also replaces a snapshot still waiting for this drain. See `Fuzz::Progress#requests`.
        @run_progress.delete(v)
        # A run that failed to start has no count for the Jobs page to show.
        @host.jobs.errored?(v.job_id) ? v.apply_progress(ev.progress) : apply_progress(v, ev.progress)
        # A setup ErrorEvent is followed by Done. Do not overwrite its durable status with
        # `done`; finish_job already applies the same errored-job guard to notifications.
        terminal = @host.jobs.errored?(v.job_id) ? "error" : v.terminal_status(ev.progress, ev.stopped, stop_reason: ev.stop_reason)
        spool_run = @spool_runs[v]?
        archive_ready = !!spool_run && !spool_run.failed? && spool_run.finished?
        v.finish_run(terminal, archive_ready: archive_ready, stop_idx: ev.stop_index)
        # A view being CLOSED (`close_subtab_at`, `stop_all`) drains its own Done while it is still
        # in `@sessions`; its job was already finished `:stopped` by the close, and a "Fuzzer:
        # N hits (stopped)" toast with a jump to a session that no longer exists is not a
        # completion — it is the close, reported a second time as a result.
        finish_job(v, ev, terminal) unless @cancelled_views.includes?(v)
      when Fuzz::ErrorEvent
        # Generation/worker errors can be followed by many queued Result events and then Done.
        # Keep the view running (and therefore unsaveable) until that terminal event drains.
        # The failure persists in the jobs center (survives the next keystroke) and shows
        # in the bottom bar. It is deliberately NOT pushed to the notification center: a
        # job error is an operational failure, not a result the human wants surfaced there
        # (and it already had two other surfaces) — see #127. It IS logged to the #124 event
        # feed (the AI firehose logs freely; only the human center suppresses it).
        @host.jobs.finish(v.job_id, :error, ev.message)
        log_event(v, :error, "Fuzzer: #{ev.message} on #{v.summary}")
        @host.status("fuzzer error: #{ev.message}", :error)
      end
    end

    # Passive-scan a fuzz result into Probe (mode-gated by the analyzer) — mirrors
    # RepeaterController#probe_scan_repeater so URLs only ever visited through the
    # Fuzzer still surface header/tech findings. Only fires when this result's
    # head/body/request were retained (the run's keep_bodies policy — :all, or
    # :matched plus this one matched); a :none run has nothing to scan, same limit
    # the Repeater path doesn't face.
    private def probe_scan_fuzz_result(result : Fuzz::Result, v : FuzzerView) : Nil
      return unless result.matched?
      return unless head = result.head
      return if head.empty?
      rec = Store::RepeaterRecord.new(
        0_i64, v.result_target_origin, result.request || Bytes.empty, v.result_http2?, false,
        nil, 0, head, result.body, nil, result.duration_us, nil, nil, http3: v.result_http3?)
      return unless detail = Probe.detail_from_repeater(rec, sent_at: Time.utc)
      @probe_rows << detail
    rescue
      # Probe must never break the Fuzzer UX
    end

    # One commit for every row the drain took: this fiber waits for the write.
    private def probe_scan_rows : Nil
      return if @probe_rows.empty?
      @probe_rows.shift(@host.session.probe.scan_details(@probe_rows, within: PROBE_SLICE))
    rescue
      @probe_rows.clear # as above
    end

    private def finish_job(v : FuzzerView, ev : Fuzz::DoneEvent, terminal : String) : Nil
      return if @host.jobs.errored?(v.job_id) # an ErrorEvent already finalized this run — the
      #                                         engine's trailing DoneEvent must not log/notify success
      summary = case terminal
                when "budget_exhausted" then "#{v.hit_label} · budget exhausted"
                when "condition_met"    then "#{v.hit_label} · condition met"
                else                         v.hit_label
                end
      @host.jobs.finish(v.job_id, :done, summary)
      # `requests` only when it DIFFERS from the payload count — retries and redirect hops
      # are the two things that make them diverge, and a run with neither should not grow a
      # second number saying the same thing twice. This is what the CLI's done line does,
      # and the number a tester inside an agreed request budget actually needs: a 3-payload
      # sweep down a redirect chain put 18 requests on the target and said "3 sent".
      p = ev.progress
      wire = p.requests > p.sent ? " / #{p.requests} requests" : ""
      ending =
        case terminal
        when "stopped"          then " (stopped)"
        when "budget_exhausted" then " (request budget exhausted — partial run)"
          # The run's own `stop_on` ended it — its goal, distinct from ^X and from the budget.
        when "condition_met" then ev.stop_reason ? " (#{ev.stop_reason})" : " (condition met)"
        else                      ""
        end
      note = "#{macro_failure_note(p)}#{FuzzerController.run_notes(v, p)}"
      level, msg = FuzzerController.done_line(v, "#{wire}#{FuzzerController.run_facts(p)} on #{v.summary}#{ending}",
        Hotkeys.expand_menu_paths(@host.session.registry, note))
      log_event(v, level, msg)
      @host.notifications.push(level, msg, goto_for(v), source: "fuzzer")
      # No ✓ on a run that mostly failed. Not `:error` either: that kind pushes the line into the
      # ring a second time, and the push above already carries it with its jump.
      @host.status(msg, level.in?(:error, :warn) ? :plain : :done) if Settings.notify_toast?
    end

    # The completion line and its level. `where` is everything after the sent count (the wire
    # count, the request, how the run ended). With no match rule every response "hits", so
    # the line names the missing rule instead of a hit count, and it is news rather than a
    # find: `9 hits / 9 sent` under a success toast read as nine findings.
    #
    # Errors are counted as the CLI's `done · N sent · M errors` counts them, right after the
    # sent count so a narrow status row keeps them. A run where every request failed is an
    # error, not a sweep: a dead port used to finish as "✓ 200 sent"; most failing is a warning.
    def self.done_line(v : FuzzerView, where : String, note : String) : {Symbol, String}
      total = v.result_count
      errors = v.error_count
      # ROWS that failed. `errors` also counts retry attempts, so a run whose retries all
      # answered read as "all N failed".
      failed = v.failed_count
      matched = v.run_selective? ? v.matched_count : 0
      return {:error, "Fuzzer: all #{total} failed#{where}#{note}"} if Fuzz.all_failed?(total.to_i64, failed.to_i64, matched.to_i64)
      sent = "#{total} sent#{errors > 0 ? ", #{Gori.plural(errors, "error")}" : ""}#{where}"
      mostly_failed = failed * 2 > total
      return {mostly_failed ? :warn : :info, "Fuzzer: #{sent} — no match rule#{note}"} unless v.run_selective?
      n = v.matched_count
      level = mostly_failed ? :warn : n > 0 ? :success : :info
      {level, "Fuzzer: #{Gori.plural(n, "hit")} / #{sent}#{note}"}
    end

    # Two facts one line among thousands does not show: the row whose time stands far out from
    # the run's (`Fuzz::Progress#slowest`), and how many rows auto-calibration hid, without
    # which an empty table reads as an empty run. They follow the sent count, as the errors do,
    # because a status row cuts the line's end.
    def self.run_facts(p : Fuzz::Progress) : String
      String.build do |s|
        if slow = p.slowest
          s << ", slowest #" << slow.index << (slow.timed_out ? " timed out after " : " ")
          s << Fmt.dur(slow.duration_us) << " (median " << Fmt.dur(slow.median_us) << ')'
        end
        s << ", " << p.calibrated_out << " hidden as noise" if p.calibrated_out > 0
      end
    end

    # What the run knows that the counts do not say, after the completion line. The CLI prints
    # each of these as its own note; here they share the one line an operator who was not
    # watching reads.
    #   * no match rule: how many distinct answers came back, and where to see them grouped
    #     (the CLI ends the same run with its rarest shapes);
    #   * rate-limited answers: those payloads were not tested;
    #   * a gRPC length prefix a payload left stale (`Fuzz::Progress#grpc_stale`).
    def self.run_notes(v : FuzzerView, p : Fuzz::Progress) : String
      String.build do |s|
        if !v.run_selective? && !v.grouped? && (n = v.clusters.size) > 1
          s << " · " << Gori.plural(n, "shape") << ": {space:fuzz.group} in RESULTS"
        end
        if (l = p.limited) > 0
          s << " · " << l << " rate-limited (429/503), not tested"
        elsif (b = p.backed_off) > 0
          s << " · waited out " << b << " rate-limited (429/503)"
        end
        if p.grpc_stale > 0
          s << " · gRPC length prefix stale on " << p.grpc_stale << " of " << p.grpc_requests
        end
      end
    end

    # A macro that FAILED is the reason some rows are errors rather than answers, and the
    # completion line is where an operator who was not watching looks. A macro that worked adds
    # nothing to say (its steps are in History, source `macro`).
    private def macro_failure_note(p : Fuzz::Progress) : String
      (t = p.request_macro) && t.failed > 0 ? " · macro: #{t.summary}" : ""
    end

    # #124: append every fuzz completion/error to the store event feed UNCONDITIONALLY
    # (the AI firehose — see the ErrorEvent note above re: #127).
    private def log_event(v : FuzzerView, level : Symbol, msg : String) : Nil
      g = goto_for(v)
      @host.session.store.insert_event("fuzzer", "job_done", level, msg,
        goto_tab: g.try(&.tab.to_s), goto_session_id: g.try(&.session_id))
    end

    private def goto_for(v : FuzzerView) : Jobs::Goto?
      tab = @sessions.find(&.view.same?(v))
      (tab && (id = tab.db_id)) ? Jobs::Goto.new(:fuzzer, id) : nil
    end

    private def begin_worker(view : FuzzerView) : Nil
      @workers[view] += 1
    end

    private def end_worker(view : FuzzerView) : Nil
      remaining = @workers[view] - 1
      if remaining > 0
        @workers[view] = remaining
      else
        @workers.delete(view)
        # A close that gave up waiting left this view cancelled on purpose, so the worker
        # now leaving would keep reading its own cancellation. It has left; drop it.
        @cancelled_views.delete(view) if @release_pending.delete(view)
      end
    end

    # Keep draining while a producer may be blocked on a terminal/result send, so the Store
    # and temp spool are closed only after every captured fiber has left its ensure block —
    # but only until QUIESCE_DEADLINE. False means a worker outlived it and the caller must
    # NOT treat this view as reclaimed.
    private def quiesce_view(view : FuzzerView) : Bool
      deadline = @close_deadline || Time.instant + QUIESCE_DEADLINE
      while @workers[view] > 0
        return false if Time.instant >= deadline
        drain_events
        sleep 1.millisecond
      end
      # Bounded too: another tab's fast sweep can refill the queue on every pass.
      while Time.instant < deadline && drain_events
      end
      true
    end

    # One ownership exit for explicit close and peer reconciliation. Cancellation remains in
    # the set only while a worker can observe it; retaining a closed view here would retain its
    # entire 64 MiB result window for the rest of the project lifetime.
    private def release_view_resources(view : FuzzerView, cancel : Bool) : Nil
      drained = true
      if cancel
        @cancelled_views.add(view)
        view.request_stop
        drained = quiesce_view(view)
      end
      if spool_run = @spool_runs.delete(view)
        @spool.delete(spool_run)
      end
    ensure
      # Only when nothing of this view is still running. A worker past the deadline still
      # decrements @workers and still reads @cancelled_views on its way out, so clearing
      # either here would put a live fiber back on the uncancelled path; `end_worker`
      # finishes the job instead.
      if drained
        @workers.delete(view)
        @cancelled_views.delete(view)
      else
        @release_pending.add(view)
        @host.status("fuzz session closed — a worker is still winding down in the background")
      end
    end

    # Focus a fuzz sub-tab by persisted id (notification "jump to result").
    def reveal_session(id : Int64, activate : Proc(Nil)) : Bool
      return false unless idx = @sessions.index { |t| t.db_id == id }
      activate.call
      jump_subtab(idx)
      true
    end

    # --- run lifecycle ---
    def fuzz_run : Nil
      return unless v = current_view
      return @host.status("project is closing") if @closing
      if v.saving_results? || v.loading_results?
        @host.status(v.loading_results? ? "loading results — wait" : "saving results — wait for the database commit")
        return
      end
      if v.running?
        @host.status("fuzz running — #{shortcut_label("fuzz.stop")} to stop", :busy)
        return
      end
      # Flush any trailing Done/Error from a just-finished run before we rebind
      # job_id below. The engine sends its terminal event onto @fuzz_events BEFORE
      # the fiber's `ensure` flips running? false, so a ^R landing in that window
      # would otherwise apply the stale event to the NEW run's job (premature/wrong
      # "done", orphaned bottom-bar spinner). Draining now settles the old job first.
      drain(runs: true)
      engine, err = v.build_engine(!@host.session.config.insecure_upstream?,
        @host.session.scope, @host.session.host_overrides, @host.session.store)
      unless engine
        # :error so the Notifications card keeps it: a plan refusal is a sentence the 59-column
        # toast cuts mid-way, and the next keypress replaced it.
        @host.status(err || "can't run", :error)
        return
      end
      total = begin
        engine.total
      rescue ex
        @host.status("fuzz: #{ex.message}", :error)
        return
      end
      # Judged, like `gori run fuzz`'s and MCP's gates, on what the run can SEND: a positive
      # Max requests caps the wire, so it bounds the prompt too (#1209).
      bound = Fuzz.request_bound(total, v.config.max_requests, engine.macro_requests(total))
      # A re-run replaces RESULTS and deletes the last run's private spool, so a finished run
      # nobody saved is gone for good — the loss `load_saved_run` asks about first. Asked only
      # when ⇧E could still keep it (`results_saveable?`) AND it found something
      # (`results_have_findings?`): tweak-and-re-run is the Fuzzer's loop, and a card on every
      # ^R over a sweep with no hits was friction with nothing to protect. It is NOT a danger
      # card either — ↵ runs, so `^R ↵` always runs, and the card is a pause that names the hits.
      unsaved = v.results_saveable? && v.results_have_findings? ? replace_unsaved_line(v) : nil
      # What makes this run not the one the tab looks set up for. It was said only on the
      # run-start line, after the first requests had gone, where the next keypress replaced it.
      warned = run_warnings(v, engine, total)
      if bound.nil? || bound > CONFIRM_THRESHOLD
        e = engine
        # Name the archive policy: `keep: interesting` spools only the interesting rows, so the
        # confirm should not promise "every result is spooled" (issue #1240).
        spooled = v.config.keep.interesting? ? "Only interesting results (matched + error/re-send/incomplete/stop) are spooled" : "Every result is privately spooled"
        # One card, not two in a row: the large-run question gains the unsaved line.
        @host.confirm("RUN FUZZ", "Send #{bound ? bound.to_s : "an unknown number of"} requests to #{v.target_origin}?\n#{spooled}; the pane keeps at most 5,000 rows / 64 MiB.#{payload_confirm(v)}#{warned.try { |w| "\n#{w}" }}#{unsaved.try { |u| "\n#{u}" }}",
          confirm_label: "run", danger: false) { start_run(v, e, total) }
      elsif unsaved
        e = engine
        @host.confirm("REPLACE UNSAVED RESULTS", "Start a new run?#{warned.try { |w| "\n#{w}" }}\n#{unsaved}",
          confirm_label: "run", danger: false) { start_run(v, e, total) }
      elsif warned
        # Not a danger card: ↵ runs, as on the two above. A CL desync test leaves a body
        # unframed on purpose, and `^R ↵` still sends it.
        e = engine
        @host.confirm("RUN FUZZ", "Send #{bound} requests to #{v.target_origin}?\n#{warned}",
          confirm_label: "run", danger: false) { start_run(v, e, total) }
      else
        start_run(v, engine, total)
      end
    end

    # The sentence both REPLACE UNSAVED RESULTS cards say (a re-run here, a history load in
    # `load_saved_run`), with the key that keeps the rows: cancel, save, then run or load.
    private def replace_unsaved_line(v : FuzzerView) : String
      save = Shortcut.label(@host.session.registry, "fuzz.save-results")
      hits = v.results_have_findings? ? " (#{v.hit_label})" : ""
      notice = "The current #{v.result_count}-row run#{hits} has not been saved and will be replaced."
      save ? "#{notice}\nCancel first to save it (#{save})." : notice
    end

    private def start_run(v : FuzzerView, engine : Fuzz::Engine, total : Int64?) : Nil
      # A key handled in the same tick as the exit, after stop_all: the feed is detached, so
      # nothing would ever read this run's events (RunFeed).
      return @host.status("project is closing") if @run_feed.detached?
      # A peer may have closed this session (reconcile evicted the tab) while its RUN FUZZ
      # confirm dialog was pending — don't launch an unstoppable engine fiber + orphaned job
      # into a detached view whose events drain_events would then drop forever.
      unless tab = @sessions.find(&.view.same?(v))
        @host.status("fuzz session no longer open — run cancelled")
        return
      end
      save_current
      if old = @spool_runs.delete(v)
        @spool.delete(old)
      end
      @cancelled_views.delete(v)
      @run_progress.delete(v)
      # Hand the engine over BEFORE anything can be sent, so ^X reaches it even during
      # calibration — which runs outside `engine.run` and so outside the in-loop stop check.
      v.engine = engine
      v.begin_run(total)
      spool_run = begin
        @spool.start(v.saved_run_meta(tab.db_id))
      rescue ex
        @host.status("temporary fuzz archive unavailable: #{ex.message} — run continues with a bounded view")
        nil
      end
      @spool_runs[v] = spool_run if spool_run
      v.job_id = @host.jobs.start(:fuzz, v.summary, goto: goto_for(v))
      events = @fuzz_events
      io_events = @fuzz_io_events
      # Every send goes through the feed, so a project exit cannot park this fiber on a channel
      # nobody reads again (RunFeed). A dropped delivery does not end the loop: `engine.run`
      # is consumed to the end, so the stopped engine unwinds and closes its pool.
      feed = @run_feed
      progress = @run_progress
      cancelled = @cancelled_views
      generation = v.run_generation
      calibrate = engine.auto_calibrate? # the run's own config, not the form the operator keeps editing
      done_sent = false
      error_sent = false
      spool_lost = false
      begin_worker(v)
      spawn(name: "gori-fuzz") do
        engine.calibrate_baseline if calibrate
        engine.run do |ev|
          case ev
          when Fuzz::ProgressEvent
            progress[v] = ev.progress unless feed.detached?
          when Fuzz::ResultEvent
            # A slow disk holds this fiber, and through the engine's queue the sweep (P6). A full
            # or failed spool becomes unavailable, but the authorized sweep and bounded display
            # continue. Say so at the FIRST rejection: from here the run can no longer be saved
            # whole, and the operator who only learns that from "complete archive unavailable" at
            # the end has already spent the sweep. Reported through the IO channel because the
            # status line, like every view mutation, belongs to the Runner fiber.
            #
            # A closing tab's spool is about to be deleted, and the Runner waits for this fiber:
            # nothing more goes in.
            if (run = spool_run) && !spool_lost && !cancelled.includes?(v) && !run.append(ev.result)
              spool_lost = true
              feed.deliver(io_events, SpoolLost.new(v, generation,
                run.error || "the temporary archive stopped accepting results"))
            end
            feed.deliver(events, {v, ev}, ev.result.held_bytes)
          when Fuzz::ErrorEvent
            error_sent = true
            feed.deliver(events, {v, ev})
          when Fuzz::DoneEvent
            terminal = v.terminal_status(ev.progress, ev.stopped, error_sent, ev.stop_reason)
            spool_run.try(&.finish(ev.progress.sent, ev.progress.matched,
              ev.progress.errors, terminal))
            feed.deliver(events, {v, ev})
            done_sent = true
          end
          # A detached feed halts the run too: nothing will read what it sends from here.
          engine.stop if v.stop_requested? || feed.detached?
        end
      rescue ex
        ::Log.error(exception: ex) { "fuzz run fiber died" }
        unless done_sent
          engine.stop
          unless error_sent
            feed.deliver(events, {v, Fuzz::ErrorEvent.new("#{ex.class}: #{ex.message}")})
          end
          spool_run.try(&.abort(reason: "fuzz run failed before spool completion"))
          feed.deliver(events, {v, Fuzz::DoneEvent.new(Fuzz::Progress.new(0_i64, total, 0_i64, 1_i64), true)})
        end
      ensure
        end_worker(v)
      end
      archive = spool_run ? "" : " · complete archive unavailable"
      @host.status("fuzzing #{v.target_origin} — #{shortcut_label("fuzz.stop")} stop#{archive}#{framing_note(v)}#{sets_note(v)}#{payload_note(v)}#{macro_note(v)}", :busy)
    end

    # What the request-time macro does to this run (#1350), on the run-start line: the steps, the
    # cadence, and — the part that changes how long the run takes — whether a one-time value
    # serialises it. The sweep runs either way, and an operator who set a per-request macro on a
    # 20-worker run otherwise finds out from the stopwatch. Empty for a run with none.
    private def macro_note(v : FuzzerView) : String
      (info = v.macro_info) ? " · #{info.line}" : ""
    end

    # How this run frames its body, for the run-start line — the way `gori run fuzz` prints it
    # on stderr before the first send: once, up front, naming the switch that decides it.
    #
    # At most ONE of the two, and they are mutually exclusive by construction: a rewrite needs a
    # declared Content-Length and an unframed body needs none. The warning is checked first
    # because it is the one that costs the whole run — the origin reads no body at all, so every
    # row is a status for a request the payload never reached. The rewrite note is the quieter
    # half but bites the same way: they typed `Content-Length: 5`, the pane still says 5, and
    # the wire carried 37.
    private def framing_note(v : FuzzerView) : String
      if v.unframed_body?
        " · warning: #{FuzzerView::UNFRAMED_BODY_NOTE}"
      elsif v.rewrites_content_length?
        " · note: #{FuzzerView::CL_REWRITE_NOTE}"
      elsif note = v.chunked_note
        " · note: #{note}"
      else
        ""
      end
    end

    # What each Project payload set read (#1352), on the run-start line: the values and flows it
    # counted, and — first, so a long line cannot cut it off — that the sensitive-value opt-in is ON.
    # Empty for a run with none.
    private def payload_note(v : FuzzerView) : String
      reports = v.payload_reports
      return "" if reports.empty?
      " · payload-from: #{reports.map(&.summary).join(" · ")}"
    end

    # The same facts for the confirm card, one line per source: the operator is about to send
    # requests built from values nobody typed, and the card is where they decide.
    private def payload_confirm(v : FuzzerView) : String
      lines = v.payload_reports.map { |r| "\npayload-from: #{r.summary}" }
      lines.join
    end

    # What the confirm card says before a run: how many groups go out, and the two findings of
    # the plan that cost a whole run (a body the origin will read as empty, and payload sets the
    # mode never draws from). One group asks nothing, as a race always went.
    private def run_warnings(v : FuzzerView, engine : Fuzz::Engine, total : Int64?) : String?
      lines = [] of String
      if engine.grouped? && total && (size = engine.race_count) && total > size
        lines << "#{-(-total // size)} groups of #{size}, one after another."
      end
      lines << "Warning: #{FuzzerView::UNFRAMED_BODY_NOTE}" if v.unframed_body?
      lines << "Note: #{v.unused_sets_note}" unless v.unused_payload_sets.zero?
      lines.empty? ? nil : lines.join("\n")
    end

    # Payload-set rows this run's MODE will never draw from, on the same run-start line and for
    # the same reason as `framing_note`: the sweep runs either way, and an operator who added a
    # second set without leaving Sniper otherwise watches a run that swept the first list into
    # every position and reports it as complete. Its own segment rather than an arm of
    # `framing_note` — that pair is mutually exclusive by construction and this is a different
    # axis, so a run can legitimately owe both sentences.
    private def sets_note(v : FuzzerView) : String
      v.unused_payload_sets.zero? ? "" : " · note: #{v.unused_sets_note}"
    end

    # The three RESULTS-pane views, as verbs: sort column, matched-only lens, distribution
    # sidebar. Each answers with the view's own one-line report. They act on the session in
    # front whatever pane holds focus — a sort is a property of the results, not of the
    # cursor — and say so when there is nothing to sort yet.
    def fuzz_cycle_sort : Nil
      return @host.status("no fuzz session") unless v = current_view
      @host.status(v.cycle_sort)
    end

    def fuzz_toggle_matched : Nil
      return @host.status("no fuzz session") unless v = current_view
      @host.status(v.toggle_matched_only)
    end

    def fuzz_toggle_dist : Nil
      return @host.status("no fuzz session") unless v = current_view
      @host.status(v.toggle_dist)
    end

    def fuzz_toggle_group : Nil
      return @host.status("no fuzz session") unless v = current_view
      @host.status(keys(v.toggle_grouped))
    end

    def fuzz_stop : Nil
      return unless (v = current_view) && v.running?
      v.request_stop
      @host.status("stopping…", :busy)
    end

    def results_saveable? : Bool
      current_view.try(&.results_saveable?) == true
    end

    # Shift-E copies the complete private spool into the project. The bounded pane is only a
    # display window and is never the persistence source.
    def fuzz_save_results : Nil
      return unless tab = current_tab_obj
      view = tab.view
      if id = view.saved_run_id
        @host.status("fuzz results already saved as run ##{id}")
        return
      end
      return @host.status("finish a fuzz run before saving its results") unless view.results_saveable?
      session_id = tab.db_id
      return @host.status("fuzz session is not persisted — save unavailable") unless session_id

      spool_run = @spool_runs[view]?
      return @host.status("complete fuzz archive unavailable for this run") unless spool_run && !spool_run.failed?
      count = spool_run.written
      bytes = spool_run.accepted_bytes
      @host.confirm("SAVE FUZZ RESULTS",
        "Permanently save #{Gori.plural(count, "result")} (#{Fmt.size(bytes)}) in this project?",
        confirm_label: "save", danger: false) do
        start_results_save(view, session_id)
      end
    end

    private def start_results_save(view : FuzzerView, session_id : Int64) : Nil
      return unless view.results_saveable?
      spool_run = @spool_runs[view]? || return
      meta = view.saved_run_meta(session_id)
      sent, matched, errors, status = view.saved_run_counters
      # The permanent copy is a NEW Persistence, so the stop row is handed across from the view
      # (`DoneEvent#stop_index`, kept by `finish_run`) — the spool's run row is private and is
      # deleted once this save lands, so it is not where the permanent run reads it (#1270).
      stop_idx = view.run_stop_idx
      generation = view.run_generation
      failed_run_id = view.failed_save_run_id
      view.begin_results_save
      job = @host.jobs.start(:fuzz_save, "save #{spool_run.written} fuzz results", goto: goto_for(view))
      store = @host.session.store
      completions = @fuzz_io_events
      begin_worker(view)
      spawn(name: "gori-fuzz-save") do
        persisted = nil.as(Fuzz::Persistence?)
        begin
          # This ID belongs to a local save fiber that has already stopped. A terminal-update
          # failure can leave it `saving`, so its explicit stale allowance is safe and is never
          # applied to an arbitrary history row.
          if failed = failed_run_id
            deleted = store.delete_fuzz_run_result(failed, allow_active: true, later: true)
            unless deleted.status.in?(Store::FuzzRunDeleteStatus::Deleted,
                     Store::FuzzRunDeleteStatus::NotFound)
              completions.send(SaveDone.new(view, generation, job, failed, 0_i64,
                "could not remove failed run ##{failed} before retry (project busy)"))
              next
            end
          end

          persisted = Fuzz::Persistence.new(store, meta, initial_status: "saving")
          cancelled = false
          begin
            spool_run.each_result(batch_size: 32) do |record|
              raise ResultIoCancelled.new if @closing || @cancelled_views.includes?(view)
              raise ResultCopyStopped.new unless persisted.append(record)
            end
          rescue ResultIoCancelled
            cancelled = true
          rescue ResultCopyStopped
            # Persistence already carries the concrete database/queue error.
          end
          if cancelled
            persisted.abort(sent, matched, errors, reason: "project closed during fuzz save")
            completions.send(SaveDone.new(view, generation, job, persisted.run_id,
              persisted.written, "save cancelled while project closed"))
          else
            ok = persisted.finish(sent, matched, errors, status, stop_idx: stop_idx)
            ok = false unless persisted.written == spool_run.written
            completions.send(SaveDone.new(view, generation, job, persisted.run_id,
              persisted.written, ok ? nil : (persisted.error || "project write failed")))
          end
        rescue ex
          persisted.try(&.abort(sent, matched, errors, reason: "fuzz save crashed"))
          completions.send(SaveDone.new(view, generation, job,
            persisted.try(&.run_id) || 0_i64, persisted.try(&.written) || 0_i64,
            ex.message || "save failed"))
        ensure
          end_worker(view)
        end
      end
    end

    def saved_runs : Array(Store::FuzzRunRecord)
      @host.session.store.fuzz_runs_for_tab(current_tab_obj.try(&.db_id))
    end

    # One automatic restore decision per persisted session for this project-open lifetime.
    # The initial tab calls this from initialize; other tabs call it only when selected.
    private def auto_load_current_saved_run : Nil
      return unless tab = current_tab_obj
      session_id = tab.db_id || return
      return if @auto_load_considered.includes?(session_id)
      @auto_load_considered.add(session_id)
      view = tab.view
      return if view.running? || view.saving_results? || view.loading_results? || view.result_count > 0
      begin
        return unless run = @host.session.store.latest_saved_fuzz_run(session_id)
        @auto_load_panes[session_id] = pane_state(view)
        start_saved_run_load(tab, run, automatic: true)
      rescue ex
        # A transient read failure is not a decision that this session has no history.
        @auto_load_considered.delete(session_id)
        @host.status("could not restore latest fuzz run: #{ex.message}", :error)
      end
    end

    def load_saved_run(id : Int64, replace_unsaved : Bool = false) : Nil
      run = @host.session.store.get_fuzz_run(id)
      return open_unowned_run(run) if run && run.session_id.nil?
      return unless tab = current_tab_obj
      session_id = tab.db_id || return
      view = tab.view
      return if refuse_busy_load?(view)
      if view.results_saveable? && !replace_unsaved
        @host.confirm("REPLACE UNSAVED RESULTS",
          "Load saved run ##{id}?\n#{replace_unsaved_line(view)}",
          confirm_label: "load", danger: true) { load_saved_run(id, true) }
        return
      end
      return @host.status("saved fuzz run ##{id} is gone") unless run && run.session_id == session_id
      return if refuse_unloadable?(run)
      @auto_load_considered.add(session_id)
      start_saved_run_load(tab, run)
    end

    private def refuse_busy_load?(view : FuzzerView) : Bool
      if view.running?
        @host.status("finish the current fuzz run before loading history")
      elsif view.saving_results? || view.loading_results?
        @host.status("result I/O in progress — wait before loading history")
      else
        return false
      end
      true
    end

    private def refuse_unloadable?(run : Store::FuzzRunRecord) : Bool
      if run.legacy_snapshot?
        @host.status("legacy fuzz run ##{run.id} has incomplete transport context — inspect it with `gori run fuzz show`")
      elsif run.status.in?("running", "saving")
        @host.status("saved fuzz run ##{run.id} is still #{run.status}")
      else
        return false
      end
      true
    end

    # A run no session owns opens in a tab of its own, on the first request it kept. In the tab
    # in front its answers would stand under a template that never sent them. A tab already on
    # that request with no results is reused: it is what an earlier visit to this run left, since
    # a project open restores the tab and not a run its session does not own.
    private def open_unowned_run(run : Store::FuzzRunRecord) : Nil
      if idx = @sessions.index { |t| t.view.saved_run_id == run.id }
        return jump_subtab(idx)
      end
      return if refuse_unloadable?(run)
      view = first_request_view(run)
      if idx = @sessions.index(&.view.idle_twin?(view))
        jump_subtab(idx)
      else
        open_session(view, nil)
      end
      current_tab_obj.try { |tab| start_saved_run_load(tab, run) }
    end

    private def first_request_view(run : Store::FuzzRunRecord) : FuzzerView
      request = ""
      @host.session.store.each_fuzz_result_page(run.id, 1) { |row| request = String.new(row.request || Bytes.empty) }
      view = new_fuzzer_view
      view.load_request(run.target, request, run.http2?, run.sni || "", run.http3?, evidence: true)
      view
    end

    # Where the operator is in this tab, and whether they edit it.
    private def pane_state(view : FuzzerView) : PaneState
      {@host.focus, view.focus, view.pane_insert?(:template) || view.pane_insert?(:target), view.dirty?}
    end

    # Whether a restore nobody asked for may still take the focus: not from an editor, and not once
    # the operator has moved since it `began`.
    private def untouched?(view : FuzzerView, began : PaneState) : Bool
      now = pane_state(view)
      now == began && !now[2]
    end

    private def start_saved_run_load(tab : FuzzerTab, run : Store::FuzzRunRecord,
                                     automatic : Bool = false) : Nil
      session_id = tab.db_id || return
      id = run.id
      view = tab.view
      generation = view.reserve_result_load
      job = @host.jobs.start(:fuzz_load, "load saved fuzz run ##{id}", goto: goto_for(view))
      store = @host.session.store
      completions = @fuzz_io_events
      begin_worker(view)
      spawn(name: "gori-fuzz-load") do
        total = store.fuzz_result_count(id)
        tail = store.fuzz_result_tail(id, FuzzerResultWindow::ROW_CAP, FuzzerResultWindow::BYTE_CAP)
        offset = {total - tail, 0_i64}.max
        extractors = Fuzz::Extractor.of_run(run.extractors)
        window = FuzzerResultWindow.new
        clusters = nil.as(Fuzz::Clusters?)
        since_yield = 0_i64
        cancelled = false
        begin
          store.each_fuzz_result_page(id, FuzzerResultWindow::ROW_CAP, offset) do |record|
            raise ResultIoCancelled.new if @closing || @cancelled_views.includes?(view)
            result = Fuzz::Persistence.result(record, extractors)
            window.append(result)
            # A row counts for the time it takes to read as well as for its bytes.
            since_yield += 16_384 + result.held_bytes
            next if since_yield < LOAD_SLICE
            since_yield = 0_i64
            Fiber.yield
          end
          # A run the window holds whole is grouped from the window; only a larger one pays
          # the second, whole-run pass.
          clusters = aggregate_saved_clusters(store, id, view, extractors) if window.rows.size.to_i64 < total
        rescue ResultIoCancelled
          cancelled = true
        end
        fresh = store.get_fuzz_run(id)
        if !cancelled && fresh && fresh.session_id == run.session_id
          completions.send(LoadDone.new(view, generation, job, session_id, automatic,
            fresh, window, nil, clusters))
        else
          message = cancelled ? "saved-run load cancelled" : "saved fuzz run ##{id} was deleted while it loaded"
          completions.send(LoadDone.new(view, generation, job, session_id, automatic,
            nil, FuzzerResultWindow.new, message))
        end
      rescue ex
        completions.send(LoadDone.new(view, generation, job, session_id, automatic, nil,
          FuzzerResultWindow.new, "could not load fuzz run ##{id}: #{ex.message}"))
      ensure
        end_worker(view)
      end
    end

    # The shape clusters of a reopened run count the WHOLE run (#1351), not the window: one
    # more pass on the loader fiber, over the scalar projection, holding one entry per shape.
    private def aggregate_saved_clusters(store : Store, id : Int64, view : FuzzerView,
                                         extractors : Array(Fuzz::Extractor)) : Fuzz::Clusters
      Fuzz::Persistence.clusters(store, id, extractors) do
        raise ResultIoCancelled.new if @closing || @cancelled_views.includes?(view)
      end
    end

    def delete_saved_run(id : Int64) : Nil
      run = @host.session.store.get_fuzz_run(id)
      return @host.status("saved fuzz run ##{id} is gone") unless run
      count = @host.session.store.fuzz_result_count(id)
      @host.confirm("DELETE FUZZ RUN", "Delete saved run ##{id} and #{count} results?",
        confirm_label: "delete", danger: true) do
        deleted = @host.session.store.delete_fuzz_run_result(id, later: true)
        if deleted.deleted?
          @sessions.each(&.view.forget_saved_run(id)) # a run no session owns has a tab of its own
          @host.status("deleted saved fuzz run ##{id} and #{deleted.deleted_results} results")
        else
          @host.status("saved run NOT deleted (#{deleted.status.to_s.underscore})")
        end
      end
    end

    # --- new / close / cross-tab seeds ---
    # --- SeededToolTabs hooks, for its `reopen_session` ---
    private def blank_view : FuzzerView
      new_fuzzer_view
    end

    private def save_positions(ids : Array(Int64)) : Bool
      @host.session.store.set_fuzz_session_positions(ids)
    end

    private def new_fuzzer_view : FuzzerView
      view = FuzzerView.new
      view.set_registry(@host.session.registry)
      view
    end

    def fuzz_new : Nil
      view = new_fuzzer_view
      view.load_blank
      open_session(view, nil)
      # `i/↵`, not "type": `load_blank` opens the TARGET field in READ, so bare typing edits
      # nothing — and a digit in a URL fires the global `nav.posN` tab jump instead, which
      # walks the operator off the session they just made. `repeater_new` says "edit" for the
      # same reason; this line named the mode it does not open in.
      @host.status("#{keys(EditorPane::INSERT_KEYS)} edit the target URL")
    end

    # Content-only clone of the active fuzz session (template + config; no results/links).
    # Duplicates the MARKED sub-tabs when the strip carries marks, the active one otherwise
    # (`target_subtab_indices` — the one target rule).
    def fuzz_duplicate : Nil
      if refs = batch_subtab_refs
        msg = duplicate_marked_subtabs(refs, "fuzz session") { |i| duplicate_at(i) }
        return unless msg
        @host.status("#{msg} (#{@sessions.size} open)")
        return
      end
      return @host.status("no fuzz session open to duplicate") unless current_view
      duplicate_at(@current_idx)
      @host.status("duplicated fuzz session (#{@sessions.size} open)")
    end

    # Clone sub-tab `idx` into a new session at the end of the strip. Toast-free, so the
    # single and batch arms above can each own their sentence.
    private def duplicate_at(idx : Int32) : Nil
      return unless src = view_at(idx)
      view = new_fuzzer_view
      view.duplicate_from(src)
      open_session(view, nil)
    end

    # Seed handed to RepeaterController for "Send to Repeater" (a fuzz result row → the
    # request that produced it). Same shape as MinerController::RepeaterSeed.
    record RepeaterSeed,
      target : String,
      request_text : String,
      http2 : Bool,
      sni : String?,
      tls_preset : String?,
      label : String,       # sub-tab chip + toast ("#index payload")
      note : String? = nil, # provenance when request_text is NOT the retained wire bytes
      http3 : Bool = false,
      captured : String? = nil # `RepeaterController.captured_seed`

    # True when the focused session has a result row under the cursor (gates space →
    # Send to Repeater): no run yet, or a filter that hides every row, means no request
    # to hand over.
    def result_selected? : Bool
      return false unless view = current_view
      return false unless result = view.selected_result
      !view.result_display_truncated?(result)
    end

    # The selected result as a Repeater-ready request; nil when nothing is selected.
    def selected_repeater_seed : RepeaterSeed?
      return nil unless v = current_view
      return nil unless r = v.selected_result
      return nil if v.result_display_truncated?(r)
      FuzzerController.repeater_seed_for(v, r)
    end

    # What Link… attaches beside the session: the selected result, or why its bytes cannot be
    # kept. nil while another pane has focus, where the act is about the session alone.
    def link_exchange : (FuzzExchange | String)?
      return unless v = current_view
      return unless v.focus == :results || v.focus == :detail
      return unless r = v.selected_result
      FuzzExchange.of(v, r, current_session_db_id)
    end

    # The selected result as ONE side of a Comparer diff; nil when nothing is selected.
    #
    # A fuzz row is exactly the comparison the Comparer is for — "this payload got a 500,
    # the baseline got a 200, what is different about the body" — and it had no way there:
    # a fuzz send is not a captured flow. `head`/`body` are nil on a run without `keep
    # bodies`, so the response half comes up empty there while the request half (the same
    # reconstruction `fuzz.repeater` seeds with) and the measured meta still work.
    def comparer_slot : ComparerSlot?
      return nil unless v = current_view
      return nil unless r = v.selected_result
      return nil if v.result_display_truncated?(r)
      FuzzerController.comparer_slot_for(v, r)
    end

    # The slot for one {session, result} pair. A class method for the same reason
    # `repeater_seed_for` is one: `comparer_slot` above only picks the pair, so a spec can
    # drive the real byte handling without standing up a Host.
    def self.comparer_slot_for(v : FuzzerView, r : Fuzz::Result) : ComparerSlot
      payload = r.payloads.join(", ")
      payload = "#{payload[0, 23]}…" if payload.size > 24
      req = v.result_request(r).bytes
      # One wire blob; split so its body is projected as a body (#1162).
      req_head, req_body = Env.split_head_body(req)
      ComparerSlot.from_exchange(
        # The source chip says "rebuilt" when the row kept no request bytes and this is a
        # reconstruction — the same caveat `fuzz.repeater` carries in its label, and it has
        # to survive into the Comparer header where the two sides are read against each other.
        v.result_request_note(r) ? "fuzz·rebuilt" : "fuzz",
        ComparerSlot.method_of(req), v.result_target_origin,
        req_head, req_body, r.head, r.body,
        # `r.length` is the DECODED body, a different measure from the head + wire body every
        # other slot states; it is only the fallback for a row that kept no bytes.
        status: r.status, duration_us: r.duration_us, error: r.error, size: r.head ? nil : r.length,
        label: "##{r.index} #{payload}".rstrip)
    end

    # The seed for one {session, result} pair. A class method because it reads no shell
    # state: `selected_repeater_seed` above only picks the pair, so a spec can drive the
    # REAL byte handling below without standing up a Host.
    def self.repeater_seed_for(v : FuzzerView, r : Fuzz::Result) : RepeaterSeed
      req = v.result_request(r)
      # `String.new`, NOT `.scrub`, and NO CRLF→LF collapse. Both used to be justified by
      # "Repeater editors store LF text", which the @eols work made false — `TextArea#set_text`
      # now round-trips each line's own terminator and the send path reads `wire_text`, so
      # collapsing here is exactly the loss F1 fixed one tab over. `.scrub` was worse than
      # cosmetic: a payload byte that is not valid UTF-8 (a hex/binary set, a decoder chain
      # emitting raw bytes) became U+FFFD in bytes this record calls the request that was sent.
      # `String.new(Bytes)` copies them through verbatim.
      text = String.new(req.bytes)
      payload = r.payloads.join(", ")
      payload = "#{payload[0, 23]}…" if payload.size > 24
      label = "##{r.index} #{payload}".rstrip
      note = v.result_request_note(r)
      # The chip/toast label carries the caveat too, not just `note`: the label is the only
      # field that reaches the operator through every consumer of this seed, and a tab holding
      # a reconstruction should keep saying so after the toast has gone.
      label = "#{label} · reconstructed" if note
      RepeaterSeed.new(v.result_target_origin, text, v.result_http2?, v.result_sni,
        v.result_tls_preset, label, note, v.result_http3?,
        RepeaterController.captured_seed(text, v.captured_seed, r.payloads.join('\n')))
    end

    # ⇧I from History (or Issues evidence): open a captured flow as a fuzz session.
    # `param` (the Params tab's row) marks that parameter's value on the way in, as `--param`
    # does; a name the request does not carry marks nothing and the tab opens unmarked.
    def fuzz_flow(id : Int64, param : String? = nil) : Nil
      return unless detail = @host.session.store.get_flow(id)
      view = new_fuzzer_view
      view.load(detail)
      marked = param.try { |name| view.mark_param(name) }
      open_session(view, id)
      @host.status(marked ? "fuzzer: #{view.summary} — #{marked}" : "fuzzer: #{view.summary} — #{setup_hint}")
    end

    # Turn a Repeater request (or any reconstructed request) into a fuzz session. `flow_id` as in
    # `RepeaterController#repeater_from_request`: that capture's bytes re-sent, not a draft.
    def fuzz_from_request(target : String, request_text : String, http2 : Bool, sni : String?,
                          http3 : Bool = false, flow_id : Int64? = nil, captured : String? = nil) : Nil
      view = new_fuzzer_view
      view.load_request(target, request_text, http2, sni || "", http3, evidence: !flow_id.nil?, captured: captured)
      open_session(view, flow_id)
      @host.status("fuzzer ← request — #{setup_hint}")
    end

    private def setup_hint : String
      key = Shortcut.direct(@host.session.registry, "fuzz.automark")
      config = Shortcut.legend(Hotkeys.retag("^O"))
      key ? "#{key} auto-mark · #{config} config" : "Focus Template · #{config} config"
    end

    private def open_session(view : FuzzerView, flow_id : Int64?) : Nil
      # The OUTGOING tab first. `goto_tab` below flushes "the current fuzz tab", and by then
      # that is the new one — so a dirty session the operator left with ^N / Duplicate / a
      # notification jump was never written and vanished at quit.
      save_current
      tab = FuzzerTab.new(view, flow_id, persist_new(view, flow_id))
      @sessions << tab
      # A session created in this controller lifetime has no prior saved run to restore.
      if id = tab.db_id
        @auto_load_considered.add(id)
      end
      @current_idx = @sessions.size - 1
      reveal_active_subtab
      @host.goto_tab(:fuzzer)
    end

    private def persist_new(view : FuzzerView, flow_id : Int64?) : Int64?
      id = @host.session.store.insert_fuzz_session(view.target, view.template_text, view.http2?,
        view.sni_override, view.config_json, flow_id || view.captured_ref,
        @sessions.size, view.name, http3: view.http3?)
      id == 0 ? nil : id
    end

    # ^W closes the MARKED sub-tabs when the strip carries marks, the active one otherwise
    # (`target_subtab_indices` — the one target rule). Refusals are per-tab and are reported
    # by the batch rather than aborting it, so one session mid-write can't strand the other
    # four the operator asked to close.
    def request_close : Nil
      return unless tab = current_tab_obj
      if refs = batch_subtab_refs
        @host.confirm("DELETE FUZZ SESSIONS", "#{marked_subtab_question("Delete", refs)}\nEvery saved run and unsaved result is deleted for good.\n#{keys("{space:fuzz.reopen}")} brings back the last #{ClosedSubtabs::LIMIT} templates and configs in this window.",
          confirm_label: "delete", danger: true) { close_marked_fuzzers(refs) }
        return
      end
      if reason = close_subtab_refusal(@current_idx)
        @host.status(reason)
        return
      end
      ref = subtab_ref(@current_idx)
      @host.confirm("DELETE FUZZ SESSION", "Delete fuzz session “#{tab.view.summary}” and its saved runs?\nIts unsaved results and every saved run are deleted for good.\n#{keys("{space:fuzz.reopen}")} brings back the template and config in this window.",
        confirm_label: "delete", danger: true) { close_named(ref) }
    end

    # Every run is told to stop before the first tab is waited for, and they share one wait: one
    # after the other, each marked tab held the screen for up to two seconds of its own.
    private def close_marked_fuzzers(refs : Array(SubtabRef)) : Nil
      resolve_subtab_refs(refs).each do |i|
        @sessions[i].view.request_stop unless close_subtab_refusal(i)
      end
      @close_deadline = Time.instant + QUIESCE_DEADLINE
      msg = begin
        close_marked_subtabs(refs)
      ensure
        @close_deadline = nil
      end
      auto_load_current_saved_run # once for the batch, not once per close
      @host.status(msg)
      @host.resolve_subtab_focus
    end

    # Why this fuzz session cannot close right now. Three conditions, and they were spread
    # across `request_close` and `close_tab` before: the batch driver has to ask ONE question
    # per sub-tab (it never opens that tab's own confirm), so they live here and both arms
    # read them.
    def close_subtab_refusal(idx : Int32) : String?
      return nil unless tab = @sessions[idx]?
      if tab.view.saving_results? || tab.view.loading_results?
        return "result I/O in progress — wait before closing this fuzz session"
      end
      if (session_id = tab.db_id) &&
         (active = @host.session.store.fuzz_runs(session_id).find(&.status.in?("running", "saving")))
        return "saved run ##{active.id} is still #{active.status} in another writer — " \
               "wait before closing (or remove a crashed row with CLI --force-stale)"
      end
      nil
    end

    def close_tab : Nil
      return if @current_idx < 0 || @current_idx >= @sessions.size
      if reason = close_subtab_refusal(@current_idx)
        @host.status(reason)
        return
      end
      orphaned = close_subtab_at(@current_idx)
      auto_load_current_saved_run
      @host.status(TabClose.message(@sessions.empty? ? "closed — none open (#{keys("{fuzz.new} new · {history.fuzz} from History")})" : "closed (#{@sessions.size} open)", orphaned))
    end

    # Close sub-tab `idx` and report whether the store rolled its DELETE back. Toast-free and
    # index-taking, so a batch can loop it; the caller checks `close_subtab_refusal` first.
    protected def close_subtab_at(idx : Int32) : Bool
      return false if idx < 0 || idx >= @sessions.size
      tab = @sessions[idx]
      was_running = tab.view.running?
      copy = blank_view
      copy.reopen_from(tab.view)
      release_view_resources(tab.view, cancel: true)
      # Finish the job NOW: once the view leaves @sessions, no later event may own its spinner.
      @host.jobs.finish(tab.view.job_id, :stopped, "closed") if was_running
      # The store reports whether the DELETE committed. The tab leaves the list either way —
      # the operator asked to close it — but a rolled-back batch leaves the saved session on
      # disk, so it reappears on the next project open. Saying so is the difference between a
      # transient failure and one that looks like the close simply did not work.
      orphaned = (id = tab.db_id) ? !@host.session.store.delete_fuzz_session(id, later: true) : false
      @sessions.delete_at(idx)
      unless orphaned
        closed_subtabs.remember(copy.label(Chrome::SUBTAB_LABEL_MAX), copy.held_bytes) { reopen_session(copy, tab.flow_id, idx) }
      end
      # Closing a tab to the LEFT slides the active one down; a bare clamp would read that as
      # "stay put" and land the operator on its neighbour.
      @current_idx -= 1 if idx < @current_idx
      @current_idx = @sessions.empty? ? -1 : @current_idx.clamp(0, @sessions.size - 1)
      orphaned
    end

    # Hits no saved run holds, across the sub-tabs: what leaving the project would lose.
    def unsaved_hits : Int64
      @sessions.sum(0_i64, &.view.unsaved_hits)
    end

    # Halt EVERY running sweep, not just the current tab's — the project-level exits
    # (leave project / quit) close the whole Runner, so they need per-tab close's
    # `request_stop` + `jobs.finish` pair applied to all of them. Without it the run
    # fibers keep their own sockets and keep hitting the target after the operator is
    # back at the picker. Same order as close_tab: stop first, then finish the job, since
    # once the Runner unwinds `drain_events` never runs again to see the Done event.
    def stop_all : Nil
      return if @closing && @workers.empty?
      @closing = true
      @sessions.each do |tab|
        @cancelled_views.add(tab.view)
        if tab.view.running?
          tab.view.request_stop
          @host.jobs.finish(tab.view.job_id, :stopped, "project closed")
        end
      end
      # Bounded for the same reason quiesce_view is: this runs on the Runner fiber as the
      # project closes, and a sweep parked in an in-flight request must not hold the whole
      # TUI. What is left after the deadline is torn down by the spool's own directory
      # teardown, and by `reap_stale_directories` on the next start if this process dies.
      deadline = Time.instant + QUIESCE_DEADLINE
      until @workers.empty? || Time.instant >= deadline
        drain_events
        sleep 1.millisecond
      end
      # Past the deadline nothing will drain @fuzz_events again: a run still out would park its
      # forwarder on the full channel forever, pinning its view, engine and this controller.
      @run_feed.detach
      while drain_events
      end
      @spool_runs.clear
      @cancelled_views.clear
      @release_pending.clear
      @workers.clear
      @spool.close
    end

    # --- persistence ---
    # False when the store refused the write (the refusal is already on the status line).
    def save_current : Bool
      (tab = current_tab_obj) ? save_tab(tab) : true
    end

    # EVERY dirty tab, for the exits that close the whole Runner (quit, leave project): only
    # the current tab used to be flushed there, so an edit left on any other sub-tab was lost.
    def save_all : Bool
      @sessions.map { |tab| save_tab(tab) }.all?
    end

    private def save_tab(tab : FuzzerTab) : Bool
      return true unless (id = tab.db_id) && tab.view.dirty?
      v = tab.view
      cfg = v.config_json
      unless @host.session.store.update_fuzz_session(id, v.target, v.template_text, v.http2?, v.sni_override, cfg, v.name,
               http3: v.http3?, typed_over: v.typed_over_capture?)
        @host.status("session NOT saved (project busy, or closed in another gori) — the tab stays dirty")
        return false
      end
      v.mark_config_synced(cfg)
      v.clear_dirty
      true
    end

    private def notify_peer_tab(row : Store::FuzzSessionRecord) : Nil
      label = row.name.try(&.presence) || "##{row.id}"
      @host.notifications.push(:info, "Fuzzer tab added: #{label}", Jobs::Goto.new(:fuzzer, row.id), source: "app")
    end

    # Live converge with fuzz_sessions after a data_version bump (own save or peer).
    # Soft-sync request side only — never full restore() (would wipe results + force
    # focus=:template).
    def reconcile : Nil
      rows = @host.session.store.fuzz_sessions
      by_id = rows.index_by(&.id)
      cur_db = current_tab_obj.try(&.db_id)
      cur_view = current_tab_obj.try(&.view)

      @sessions.each do |tab|
        next unless (id = tab.db_id) && (row = by_id[id]?)
        next if fuzz_tab_locked?(tab)
        v = tab.view
        next if v.session_side_matches?(row)
        v.apply_peer_session(row)
      end

      local_ids = @sessions.compact_map(&.db_id).to_set
      rows.each do |row|
        next if local_ids.includes?(row.id)
        view = new_fuzzer_view
        view.restore(row)
        @sessions << FuzzerTab.new(view, row.flow_id, row.id)
        notify_peer_tab(row)
      end

      removed = [] of FuzzerTab
      @sessions.reject! do |tab|
        drop = if id = tab.db_id
                 !by_id.has_key?(id) && !fuzz_tab_locked?(tab)
               else
                 false
               end
        removed << tab if drop
        drop
      end
      removed.each do |tab|
        release_view_resources(tab.view, cancel: false)
        if id = tab.db_id
          @auto_load_considered.delete(id)
        end
      end

      @sessions.sort_by! do |tab|
        if (id = tab.db_id) && (row = by_id[id]?)
          {row.position, id}
        else
          {Int32::MAX, Int64::MAX}
        end
      end

      @current_idx = reanchored_index(cur_db, cur_view)
      auto_load_current_saved_run
    end

    def current_session_db_id : Int64?
      current_tab_obj.try(&.db_id)
    end

    def db_id_at(idx : Int32) : Int64?
      @sessions[idx]?.try(&.db_id)
    end

    # Don't clobber a tab mid-edit or mid-run (mirrors Repeater).
    private def fuzz_tab_locked?(tab : FuzzerTab) : Bool
      v = tab.view
      v.running? || v.saving_results? || v.loading_results? || v.dirty? || v.pane_insert?(:template) || v.pane_insert?(:target) ||
        # Its Payload set card applies by position, and a peer's sets move the positions.
        (@host.overlay.in?(:fuzz_set, :fuzz_advanced) && current_view.same?(v))
    end
  end
end
