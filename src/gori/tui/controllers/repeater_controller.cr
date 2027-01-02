require "../tab_controller"
require "../traffic_empty_state"
require "../repeater_view"
require "./request_editor_tab"
require "../clipboard"
require "../copy_menu"
require "../../redact/policy"
require "../subtab_picker"
require "../../env"
require "../../store"
require "../../probe"
require "../../hotkeys"
require "../../repeater/engine"
require "../../repeater/h2_engine"
require "../../repeater/ws_engine"
require "../../repeater/ws_session"
require "../../repeater/minimize"
require "../../repeater/plan"
require "../../repeater/timing"
require "../../fuzz/engine"
require "../../plural"

module Gori::Tui
  # One open repeater session (a "sub-tab" under the top-level Repeater tab). Each carries
  # its own RepeaterView (editor state, last result, scroll, focus etc.). `flow_id` is the
  # source flow when opened from History (^R), or nil for a hand-authored blank request
  # (^N). `db_id` is the persisted `repeaters` row id (nil only transiently if the store
  # was closing) — the key the cross-session reconcile matches local tabs against.
  #
  # A class, so a save that moves the tab to a row of its own (`save_beside_peer`) is seen by a
  # send that already holds the tab.
  class RepeaterTab
    getter view : RepeaterView
    getter flow_id : Int64?
    property db_id : Int64?
    # The row as this tab last read or wrote it: what its next save expects to still find.
    property row : Store::RepeaterRecord?
    # The stored WebSocket frames this tab last compared itself with (`repeater_frames_stamp`).
    property frames_stamp : {Int64, Int64}? = nil
    # Its INSERT did not commit, so the next save makes the row. A session-only tab never owes one.
    property? owes_row : Bool

    def initialize(@view, @flow_id, @db_id, @row = nil, @owes_row = false)
    end
  end

  # The Repeater tab: a workbench of independent repeater sessions (sub-tabs). Owns the
  # @repeaters array, the active index, and the off-fiber result channel. The single
  # most invariant-heavy controller — preserves: reconcile-by-VIEW-identity,
  # V11 persist-on-success-only, inflight cleared in the send fiber's `ensure`,
  # save-on-leave. The sub-tab STRIP + the rename prompt are shell-owned chrome that
  # reach in through the small public API below.
  class RepeaterController < TabController
    include RequestEditorTab

    def initialize(host : Host)
      super(host)
      # Re-open repeater tabs persisted for this project — they survive a reopen AND the
      # request side syncs across sessions on the same project DB. A tab's last send response
      # (V11) is restored here, and by `reconcile` for a tab with no answer of its own yet.
      @repeaters = [] of RepeaterTab
      @host.session.store.repeaters.each { |r| @repeaters << restored_tab(r) }
      @current_repeater_idx = @repeaters.empty? ? -1 : 0
      # Sub-tab filter state (issue #121) lives in TabController now (shared across the
      # workbench tabs); Repeater opts in via subtab_filter_enabled? below.
      # Repeater round-trips run off the UI fiber and deliver their Result here; the run
      # loop applies it to the originating view on a later tick (buffered so a finished
      # repeater never blocks its background fiber).
      # The third slot is the History recorder's note — nil when nothing was recorded, else the
      # flow id or the reason the write did not land. It rides the SAME hand-off rather than
      # `@host.status` because the recording happens on the send fiber (see `repeater_send`), and
      # a status line written from there would race the run loop's own.
      @unrecorded_notice = false
      # Sized to the largest batch one `^R` can start (a marked-set send, capped at
      # `Runner::BATCH_SUBTAB_CAP`) rather than to 8. The hand-off at the foot of a send
      # fiber is a non-blocking `select … else`, and its documented job is to DROP a result
      # whose project the operator already left — not to absorb backpressure. At eight slots
      # a twenty-tab send against a fast origin routinely filled it inside one `poll_event`
      # window and threw responses away silently: the pane simply kept showing the previous
      # one. Sizing the buffer to the gesture puts the `else` branch back to meaning only
      # what it says it means.
      @repeater_results = Channel({RepeaterView, Repeater::Result, String?, String?}).new(Runner::BATCH_SUBTAB_CAP)
      # WebSocket repeater transcripts arrive on their own channel (a distinct result
      # type from HTTP) and are applied by the same drain on a later tick.
      # Same size, same reason: `repeater_send` routes a WS sub-tab here, and a marked set
      # can be all WebSocket tabs.
      @ws_results = Channel({RepeaterView, Repeater::WsEngine::Result, String?}).new(Runner::BATCH_SUBTAB_CAP)
      # A persistent WS session's connect runs off the UI fiber (the dial blocks), and hands
      # back the opened session + handshake here (#1630). One tab connects at a time; the
      # small buffer just avoids a parked connect fiber if the drain is a tick behind.
      @ws_open_results = Channel({RepeaterView, Repeater::WsSession::Opened, Array(Bool)}).new(4)
      # Marked sub-tabs sent as ONE group (one connection, or all at once) come back together:
      # each member's view, its result and the digest of the request that went out.
      @group_results = Channel({RepeaterSendCard::Mode, Array({RepeaterView, Repeater::Result, String})}).new(8)
      # How the marked set last went out, so the next `^R` on the same marks opens on it. The
      # revision moves when a mark is added, dropped or cleared, which starts over at Separately.
      @last_marked_send = nil.as({Int32, RepeaterSendCard::Mode}?)
      # "Minimize request" fires many probe sends off the UI fiber; it streams Progress
      # pings and one terminal Report back here (a union type — Progress or Report), drained
      # by drain_results. Only one minimize runs at a time (tracked by @minimize_job).
      @minimize_events = Channel({RepeaterView, Repeater::Minimize::Progress | Repeater::Minimize::Report}).new(256)
      # {view, Jobs id, start-of-run request snapshot} of a running minimize. The snapshot
      # guards the writeback: if the user edited the request mid-run we must not overwrite it.
      # One 1-element `[cancelled]` cell per in-flight WS connect (#1630): the connect fiber
      # reads it as its dial cancel, and a project-level exit flips them so a dial completing
      # after the leave closes its own socket. The drain drops a cell once its connect lands.
      @ws_connect_flags = [] of Array(Bool)
      @minimize_job = nil.as({RepeaterView, Int32, String}?)
      # The running minimize's cancel token, held beside @minimize_job rather than inside it so
      # the tuple keeps meaning exactly what its comment says. Set together with @minimize_job,
      # cleared together with it; `stop` on it is what makes the background fiber stop reaching
      # the origin (see Repeater::Minimize::Stop).
      @minimize_stop = nil.as(Repeater::Minimize::Stop?)
      # Differential timing analysis (#1246): the fiber streams a progress tick (pairs done) here
      # and one terminal Report; `drain_results` shows progress and stashes the finished report
      # for the shell to open as a card. `@timing_stop` is the flag the fiber polls so esc, closing
      # the sub-tab or leaving the project can stop a long run mid-flight (bounded, but seconds
      # when N is large). A REFERENCE, one per run: it used to be an `Atomic(Bool)`, a struct, so
      # the fiber polled its own copy and no cancel ever reached it. `@timing_view` is the sub-tab
      # it runs against (its inflight? gate is the one-run lock, like a send).
      # Each run's stop flag doubles as its identity on these channels: a finished run's message
      # clears the lock only if it is still the CURRENT run's, so a report drained after a new run
      # began (on the same sub-tab or another) cannot unlock that one.
      @timing_progress = Channel(Int32).new(4)
      @timing_done = Channel({Repeater::Minimize::Stop, Repeater::Timing::Stats::Report, Repeater::Timing::Present::Subject}).new(1)
      # The fiber's own death (a bug, not a transport outcome — `Timing.run` gets failures back as
      # results): the message the drain shows in place of the busy status it would otherwise leave.
      @timing_failed = Channel({Repeater::Minimize::Stop, String}).new(1)
      @timing_stop = nil.as(Repeater::Minimize::Stop?)
      @timing_view = nil.as(RepeaterView?)
      # Both sub-tabs of the running pair: closing either stops the run.
      @timing_members = [] of RepeaterView
      @timing_report = nil.as({Repeater::Timing::Stats::Report, Repeater::Timing::Present::Subject}?)
      # A refusal was applied to a view inline since the last drain (see #apply_refusal) — the
      # next drain_results reports it so the shell still recomputes ^F hits and re-renders.
      @refusal_applied = false
    end

    # A request refusal as the status line shows it: `RepeaterView` has no registry, so a
    # `{space:…}` route it names is expanded here.
    private def chain_refusal(ex : Fuzz::ChainError) : String
      Hotkeys.expand_menu_paths(@host.session.registry, ex.message || "")
    end

    def tab : Symbol
      :repeater
    end

    def command_scope : Verb::Scope
      Verb::Scope::Repeater
    end

    # --- shell-facing accessors (strip machinery + orthogonal prompts read these) ---
    def count : Int32
      @repeaters.size
    end

    def empty? : Bool
      @repeaters.empty?
    end

    def any_inflight? : Bool
      @repeaters.any?(&.view.inflight?)
    end

    def answer_due? : Bool
      @repeaters.any?(&.view.answer_due?)
    end

    def current_idx : Int32
      @current_repeater_idx
    end

    def current_view : RepeaterView?
      current_repeater_tab.try(&.view)
    end

    # Display… and Protocol… rows (#1274): what the tab in front would send and draw. A row
    # that only applies to another kind of tab (the WebSocket key on an HTTP tab) has none.
    # Pretty bodies is the shell's flag (`Runner#menu_state`).
    def menu_state(verb_id : String) : String?
      return nil unless v = current_view
      display_state(v, verb_id) || protocol_state(v, verb_id)
    end

    private def display_state(v : RepeaterView, verb_id : String) : String?
      case verb_id
      when "repeater.toggle-hex"      then SpaceMenu.on_off(v.request_hex?)
      when "repeater.toggle-resp-hex" then SpaceMenu.on_off(v.resp_hex?)
      when "repeater.toggle-unicode"  then SpaceMenu.on_off(v.unicode_decoded?)
      when "repeater.toggle-diff"     then SpaceMenu.on_off(v.resp_diff?)
      when "repeater.toggle-envelope" then v.req_pane.to_s if v.decode_mode? || v.ws_mode?
      end
    end

    private def protocol_state(v : RepeaterView, verb_id : String) : String?
      case verb_id
      when "repeater.toggle-sni"                 then SpaceMenu.on_off(!v.sni_override.nil?)
      when "repeater.toggle-auto-content-length" then SpaceMenu.on_off(v.auto_content_length?)
      when "repeater.toggle-ws-key"              then SpaceMenu.on_off(v.ws_keep_key?) if v.ws_mode?
      when "repeater.toggle-grpc-reframe"        then SpaceMenu.on_off(v.grpc_reframe?) if v.grpc_mode?
      when "repeater.toggle-grpc-fields"         then SpaceMenu.on_off(v.grpc_fields?) if v.grpc_mode?
      when "repeater.cycle-tls-preset"           then v.tls_preset || "default" # the chip's word: a cycle, not on/off
      else                                            transport_row_state(v, verb_id) || ws_live_protocol_state(v, verb_id)
      end
    end

    # The two transport rows: `^V`'s (two- or three-state) and HTTP/3's own ●/○ (#825).
    private def transport_row_state(v : RepeaterView, verb_id : String) : String?
      case verb_id
      when "repeater.toggle-http2" then transport_state(v)
      when "repeater.toggle-http3" then SpaceMenu.on_off(v.http3?)
      end
    end

    # The WebSocket-specific Protocol… toggles, split out of `protocol_state` so the WS arms
    # do not push it over the complexity gate. They read on a WS tab only.
    private def ws_live_protocol_state(v : RepeaterView, verb_id : String) : String?
      return nil unless v.ws_mode?
      case verb_id
      when "repeater.toggle-ws-deflate"   then SpaceMenu.on_off(v.ws_deflate?)
      when "repeater.toggle-ws-session"   then SpaceMenu.on_off(v.ws_keep_open?)
      when "repeater.toggle-ws-heartbeat" then SpaceMenu.on_off(v.ws_heartbeat?)
      end
    end

    # ^V is two-state on an HTTP tab and three-state on a WebSocket one (WS → HTTP/1.1 →
    # HTTP/2), so a WebSocket tab names where the cycle is instead of drawing ●/○.
    private def transport_state(v : RepeaterView) : String
      return SpaceMenu.on_off(v.http2?) unless v.ws_content?
      v.ws_mode? ? "ws" : (v.http2? ? "h2" : "h1")
    end

    def line_field_editing? : Bool
      (v = current_view) ? v.focus == :target && v.pane_insert?(:target) && v.pane_drawn?(:target) : false
    end

    # The gRPC field list takes ↑/↓ and ↵ for itself, like an editor.
    def pane_captures_keys? : Bool
      super || current_view.try(&.grpc_fields?) || false
    end

    def subtab_labels : Array(String)
      @repeaters.map_with_index { |tab, i| "#{i + 1}:#{tab.view.label(Chrome::SUBTAB_LABEL_MAX)}#{tab.view.tags_label(12)}#{strip_answer(tab.view)}" }
    end

    # The answer a marked sub-tab got from the last marked send, beside its name on the strip, so
    # a group reads at a glance without opening each tab. Gone once the mark is.
    private def strip_answer(view : RepeaterView) : String
      return "" unless view.sent_marked? && @subtab_marks.marked?(view)
      view.answer_token.try { |t| "#{Chrome::CHIP_STATUS_SEP}#{t}" } || ""
    end

    protected def mcp_subtab_labels : Array(String)?
      @repeaters.map_with_index { |tab, i| "#{i + 1}:#{tab.view.mcp_label(Chrome::SUBTAB_LABEL_MAX)}#{tab.view.tags_label(12)}" }
    end

    # Overridden for the LABEL: 40 columns rather than the chip's 18, which the
    # full-width picker card has room for and reads better in. The detail column is what
    # the base would build (see TabController#search_detail) — a dim, searchable request
    # line so a session is findable by host/path/tag even when a custom name hides its
    # summary. The extra is the request itself (wire text, capped), so a session is also
    # findable by a header or body fragment the operator remembers typing.
    def subtab_search_rows : Array(SubtabPicker::Row)
      @repeaters.map_with_index do |tab, i|
        v = tab.view
        SubtabPicker::Row.new(i, v.label(40), search_detail(filter_subject(v)), search_extra(v.request_text))
      end
    end

    # --- sub-tab tag filter (issue #121; machinery lifted to TabController) ---
    # Repeater opts in with the full field language (incl. tags). Like every other strip it
    # offers the filter from the second session, which is also `repeater.filter-subtabs`' gate.
    def subtab_filter_enabled? : Bool
      true
    end

    def filter_fields : Array(String)
      %w[tag name host method status]
    end

    # The searchable projection of a session for the in-memory matcher (TUI-free).
    private def filter_subject(v : RepeaterView) : Repeater::SubtabFilter::Subject
      Repeater::SubtabFilter::Subject.new(v.name, v.summary(200), v.target, v.request_method,
        v.tags, v.status_token)
    end

    # One Subject per open session, in chip order (the base's filter projection hook).
    def filter_subjects : Array(Repeater::SubtabFilter::Subject)
      @repeaters.map { |t| filter_subject(t.view) }
    end

    def subtab_index : Int32
      @current_repeater_idx
    end

    # The tabs an exit loses for good, by kind: no row holds them, and History can rebuild
    # neither an edit made here nor a field list. An unedited one opens from its flow again.
    def temporary_sessions : Array(String)
      @repeaters.compact_map do |t|
        t.view.unsaved_kind if t.db_id.nil? && (t.view.field_list_mode? || t.view.dirty?)
      end
    end

    # Snapshot of open repeater sub-tabs for `gori mcp get_repeater_context` (embedded in
    # ui_state by the runner). Includes ephemeral WS/gRPC/decode tabs (db_id nil).
    def write_mcp_context(j : JSON::Builder) : Nil
      j.object do
        j.field "count", @repeaters.size
        j.field "active_subtab", @current_repeater_idx
        # The marked chips as the ids every repeater TOOL takes. The generic
        # `selection.marked_subtabs` block beside this one can only carry chip numbers —
        # `SubtabMarks` keys on view identity and there is no durable id in the general case
        # — so the translation belongs here, where repeater addressing already lives. An
        # ephemeral WS/gRPC tab has no `db_id` and simply drops out.
        #
        # `marked_subtab_indices`, NEVER `target_subtab_indices`: the latter falls back to the
        # ACTIVE chip when nothing is marked, and it can reach that fallback even with a
        # non-empty `@subtab_marks` — the prune inside it drops refs whose session a peer
        # deleted. The field is named `marked_*`, so a fallback here would tell an agent the
        # one session the operator happened to have open was marked.
        marked = marked_subtab_indices.compact_map { |i| db_id_at(i) }
        j.field "marked_db_ids", marked unless marked.empty?
        if tab = current_repeater_tab
          j.field "active" do
            j.object do
              j.field "subtab", @current_repeater_idx
              j.field "db_id", tab.db_id if tab.db_id
              j.field "flow_id", tab.flow_id if tab.flow_id
              tab.view.write_mcp_fields(j)
            end
          end
        end
        j.field "subtabs" do
          j.array do
            @repeaters.each_with_index do |t, i|
              j.object do
                j.field "subtab", i
                j.field "db_id", t.db_id if t.db_id
                j.field "flow_id", t.flow_id if t.flow_id
                j.field "label", t.view.mcp_label(40)
                j.field "summary", t.view.mcp_summary(60)
              end
            end
          end
        end
      end
    end

    # Show the strip from the FIRST session (not ≥2): a single repeater still labels its
    # chip and exposes the strip's space-menu (the editor body swallows space). Empty →
    # no strip (the "no repeaters" placeholder takes the full body).
    def subtab_strip_shown? : Bool
      !@repeaters.empty?
    end

    def body_badge : Symbol # :editor only while INS (or hex/chain/SNI sub-modes)
      (v = current_view) ? (v.pane_insert?(v.focus) ? :editor : :body) : :body
    end

    # Which of the three panes the keys are landing in (`TARGET · READ`, `RESPONSE`). This tab is the
    # reason the seam exists: entering the body restores the LAST-focused pane, so `5 ↵ ↵`
    # lands somewhere the screen did not say, and the number of `↹` presses to reach the
    # response could only be found by pressing one and looking.
    def body_pane_label : String?
      (v = current_view) ? v.focus.to_s.upcase : nil
    end

    def shortcut_hints(menu : HintRow::Menu? = nil) : HintRow
      row = HintRow.new(@host.session.registry, menu: menu, typing: body_takes_text?)
      unless v = current_view
        row.verb("repeater.new", "New")
        row.menu_exit("Tabs")
        return row
      end
      return v.chain_hints if v.chain_pane_active?
      case v.focus
      when :target
        target_hints(row, v, "repeater.toggle-sni", "repeater.send", "Send", "Request")
      when :response
        response_hints(row, v)
      when :request
        request_hints(row, v)
      else
        row.escape("Strip")
      end
      row
    end

    private def response_hints(row : HintRow, v : RepeaterView) : Nil
      if v.ws_mode?
        row.arrows(v.resp_pane == :handshake ? "Handshake response" : "Transcript")
      else
        row.arrows(v.resp_navigable? ? "Move" : "Scroll")
      end
      row.verb("repeater.send", "Send")
      row.command("f", "Find", :essential) if v.resp_navigable?
      if v.ws_mode?
        row.verb("repeater.toggle-decoded", "Switch", :secondary)
      elsif !v.grpc_mode?
        row.verb("repeater.toggle-diff", "Diff", :secondary)
        row.verb("repeater.toggle-hex", "Hex", :secondary)
        row.verb("repeater.toggle-pretty", "Pretty", :secondary)
      end
      row.tab("Pane", :secondary)
      row.menu_exit(selection_active? ? "Unmark" : "Strip")
    end

    private def request_hints(row : HintRow, v : RepeaterView) : Nil
      if v.request_hex?
        row.note("HEX: 0-9a-f overtype")
        row.add("Ins/Del/Backspace", "Bytes", :secondary, compact: "Ins/Del/⌫")
        row.add("Arrows", "Move", :secondary, compact: "←→↑↓")
        row.escape("Exit")
      elsif v.grpc_mode?
        grpc_hints(row, v)
      elsif v.ws_mode? || v.decode_mode?
        split_hints(row, v)
      elsif v.field_list_mode?
        field_list_hints(row, v)
      elsif v.request_insert?
        insert_hints(row)
        row.verb("repeater.send", "Send")
        row.verb("repeater.auto-mark", "Params", :extra)
        row.verb("repeater.mark-word", "Word", :extra)
        row.verb("repeater.toggle-decoded", "Point", :extra)
      else
        row.edit
        row.verb("repeater.send", "Send")
        row.verb("repeater.pretty-request", "Pretty", :secondary)
        row.verb("repeater.toggle-auto-content-length", "Auto-len", :secondary)
        row.verb("repeater.toggle-decoded", "Mark", :secondary)
        row.verb("repeater.toggle-http2", "WebSocket", :secondary) if v.ws_http_only?
        row.menu_exit(selection_active? ? "Unmark" : "Strip")
      end
    end

    private def field_list_hints(row : HintRow, v : RepeaterView) : Nil
      v.request_insert? ? insert_hints(row) : row.edit
      row.verb("repeater.send", "Send")
      return row.note("JSON [name, value] pairs") if v.request_insert?
      row.verb("repeater.toggle-http2", "HTTP/2 ⇄ HTTP/3", :secondary)
      row.menu_exit(selection_active? ? "Unmark" : "Strip")
    end

    private def grpc_hints(row : HintRow, v : RepeaterView) : Nil
      if v.grpc_fields_editing?
        row.note("Type the value")
        row.enter("Apply", :essential)
        row.escape("Cancel")
        row.verb("repeater.send", "Send")
      elsif v.grpc_fields?
        row.arrows("Pick a field")
        row.add("Enter/i", "Edit", compact: "↵")
        row.verb("repeater.send", "Send")
        row.palette("repeater.grpc-json-edit")
        row.palette("repeater.grpc-add-field")
        row.escape("Head")
        row.verb("repeater.toggle-hex", "Hex", :secondary)
      elsif v.request_insert?
        insert_hints(row)
        row.note("Type head/metadata")
      else
        row.edit("Edit head")
        row.verb("repeater.toggle-hex", "Hex-edit payload", :secondary) if v.grpc_reframable?
        row.menu_route("repeater.toggle-grpc-fields", "Fields", :secondary) if v.grpc_fields_available?
        row.tab("Pane", :secondary)
        row.menu_exit(selection_active? ? "Unmark" : "Strip")
      end
    end

    private def split_hints(row : HintRow, v : RepeaterView) : Nil
      if v.request_insert?
        insert_hints(row)
      else
        row.edit
        row.tab("Pane", :secondary)
        row.back_tab("Back")
        row.menu_exit(selection_active? ? "Unmark" : "Strip")
      end
      row.note(split_label(v))
      row.verb("repeater.toggle-decoded", "Switch")
      row.verb("repeater.toggle-http2", "HTTP", :secondary) if v.ws_mode?
      row.editor_navigation(v.request_insert?)
    end

    private def split_label(v : RepeaterView) : String
      if v.ws_mode?
        v.req_pane == :envelope ? "Handshake request" : "Messages"
      elsif v.req_pane != :decoded
        "Request envelope"
      elsif v.decode_kind? == :saml
        "SAML XML"
      else
        "GraphQL query/vars"
      end
    end

    def goto_symbol : Symbol? # the request editor + the response pane are ^G/^F-searchable
      return nil unless v = current_view
      # …and not while the FIELDS form is up: `^G`/`^F` would drive a caret through the head
      # editor, which the form has replaced on screen.
      return :repeater_request if v.focus == :request && !v.request_hex? && !v.grpc_fields?
      :repeater_response if v.focus == :response
    end

    # "" for the sub-tab on screen, else " · #N label" to end its status line. A batch send over marked sub-tabs drains
    # one result per tab into the one status line, so a result that is not the focused tab's
    # used to read as the focused tab's own (a 500 over a pane showing 200).
    def result_origin(view : RepeaterView) : String
      return "" if current_repeater_tab.try(&.view.same?(view))
      idx = @repeaters.index(&.view.same?(view))
      idx ? " · ##{idx + 1} #{view.label}" : ""
    end

    def view_at(idx : Int32) : RepeaterView?
      (0 <= idx < @repeaters.size) ? @repeaters[idx].view : nil
    end

    # The object that IS sub-tab `idx`, for the strip's mark set (#683). The view, not the
    # index: a reconcile can reorder or drop chips under a standing mark.
    def subtab_ref(idx : Int32) : SubtabRef?
      view_at(idx)
    end

    # The views a sub-tab-level action applies to: the marked ones, else the active one
    # (`target_subtab_indices`). Views rather than indices, because callers hold them across
    # a prompt or a confirm that a reconcile can reorder underneath.
    def target_views : Array(RepeaterView)
      views = [] of RepeaterView
      target_subtab_indices.each { |i| (v = view_at(i)) && views << v }
      views
    end

    # --- rendering ---
    # Cards on the canvas, no outer frame (`BodyChrome.framed`). The empty state keeps the
    # frame: with no session open there are no cards, and it is what takes the focus gold.
    def body_shell? : Bool
      current_view.nil?
    end

    def render_body(screen : Screen, rect : Rect, focus : Symbol) : Nil
      body_focused = focus == :body
      current_repeater_tab.try { |t| t.view.reveal = @host.reveal?; t.view.pretty = @host.pretty? }
      labels = subtab_strip_shown? ? subtab_labels : nil
      shell = body_shell? && focus == :body # only the empty state has a frame to gild
      subtabs_focused = focus == :subtabs
      @subtab_start = BodyChrome.framed_body(screen, rect, shell, subtabs_focused, labels, @current_repeater_idx, @subtab_start, subtab_hidden, strip_divider: subtab_strip_divider?, tab: tab, find: subtab_find_shown?, find_lit: @host.subtab_find_focused?, marked: marked_chip_set, shell: body_shell?) do |content|
        render_with_filter(screen, content, subtabs_focused) do |body|
          if v = current_view
            v.render(screen, body, focused: body_focused)
          else
            TrafficEmptyState.render(screen, body, variant: :repeater)
          end
        end
      end
    end

    # --- input ---
    # Returns false when the key should fall through to the shell keymap (rebindable
    # verbs + Global breath). READ panes own structure (nav, i/↵ INS, space menu, and
    # pane-local `x`); command letters like `y`/`d`/`p` and unmatched bare keys defer.
    def handle_body_key(ev : Termisu::Event::Key) : Bool
      key = ev.key
      if ev.ctrl? && key.lower_p?
        save_current_repeater # persist the tab before the palette takes over
        @host.open_palette
      elsif ev.ctrl? && (c = ev.char || key.to_char) && '1' <= c <= '9'
        # Switch repeater sub-tab by its (absolute) chip number — works even while editing
        # fields because of the ctrl check. jump_subtab reveals a filtered-out target.
        jump_subtab(c.to_i - 1)
      elsif LineEdit.action(ev) && line_field_editing? && (view = current_view)
        # The field being typed into takes ^A/^E/^U/^W ahead of the tab chords on those letters
        # (auto-mark, pretty, close), like every other bar (#1379, LineEdit.action).
        return edit_repeater_target(ev, view)
      elsif ev.ctrl? && key.lower_w?
        request_close
      elsif (step = LineEdit.history_action(ev)) && (view = current_view) && view.focus == :request
        return request_history_key(ev, view, step)
      elsif key.escape?
        if (view = current_view) && view.chain_pane_active?
          view.handle_chain_pane_key(ev) # an open converter list closes first; else cancel + back (^Q again saves)
        elsif (view = current_view) && view.focus == :target && view.editing_sni?
          view.exit_sni_field # leave the SNI field, back to the URL (value kept)
        elsif (view = current_view) && view.focus == :request && view.request_hex?
          view.toggle_request_hex
          @host.status("hex edit: off#{hex_exit_note(view)}") if view.hex_exit_resync
        elsif (view = current_view) && view.focus == :request && view.grpc_fields_editing?
          view.grpc_field_cancel # esc in the VALUE field → back to the list (^E again leaves the form)
        elsif (view = current_view) && view.focus == :request && view.grpc_fields?
          view.exit_grpc_fields
        elsif (view = current_view) && view.focus == :request && view.request_insert?
          view.exit_request_insert!
        elsif (view = current_view) && view.focus == :target && view.target_insert?
          view.exit_target_insert!
        else
          @host.request_focus(:subtabs)
        end
      elsif editing_motion?(ev) && (view = current_view) && view.focus == :request && view.pane_drawn?(:request)
        # ⌥/⌃ + ←/→/Home/End/⌫ are EDITOR motion (word step, buffer jump, word delete), not
        # command chords, so they reach the request pane instead of deferring. Safe against
        # the keymap by construction: a bindable chord is a LETTER/DIGIT/PUNCT (`Verb::Chord`
        # parses nothing else), and none of these are.
        return edit_repeater_request(ev, view)
      elsif (view = current_view) && response_buffer_motion?(ev, view)
        return response_buffer_motion(ev, view)
      elsif ev.ctrl? || ev.alt?
        # Any OTHER modified chord (^R send, ^X hex, ^S SNI, ^L auto-CL, …) defers to the
        # central keymap so it's rebindable. Editors never insert ctrl/alt chars, so the
        # defer is safe mid-edit; plain keys below still type literally in INS.
        return false
      else
        view = current_view
        if view.nil?
          if key.up? || key.lower_k?
            @host.request_focus(:menu)
          end
          # `space` is deferred so the empty tab has its menu (New, Paste cURL). Nothing else
          # is: a deferred letter would reach Global (`c`, `i`). Ctrl and alt chords never get
          # here; the arm above already deferred them.
          return !key.space?
        end
        # A pane the last frame did not draw takes no TEXT (#1421): render moves focus off a
        # hidden column, but a key can arrive before that frame (a paste burst), and on a body
        # too short for even the TARGET card there is no pane to move it to. Only INS is
        # gated — READ never edits, and its ↑ and `space` are the way out of a pane nobody can
        # see. Swallowed rather than deferred: a deferred letter would reach Global (`c`).
        return true if view.pane_insert?(view.focus) && !view.pane_drawn?(view.focus)
        return case view.focus
        when :request  then edit_repeater_request(ev, view)
        when :target   then edit_repeater_target(ev, view)
        when :response then handle_repeater_response(ev, view)
        else                true
        end
      end
      true
    end

    # --- request-pane toggles (keymap-driven verbs; carry the pane-gating + status) ---
    # A gRPC request flow: one whose REQUEST content-type is `application/grpc*`.
    #
    # Two things used to narrow this, and both of them hid real gRPC:
    #
    #   * `http_version == "HTTP/2"`. gRPC-Web is gRPC framing over HTTP/1.1 — it is what every
    #     browser client speaks, so the gRPC gori is most likely to see through a proxy was
    #     precisely the gRPC that opened as a plain raw tab: no deframed transcript, no
    #     hex-editable payload, no grpc-status. `Proto`'s PROTO column and the QL `proto:`
    #     filter both called it GRPC at the same time; only the Repeater disagreed.
    #   * a substring search for `"content-type: application/grpc"` over the whole head, which
    #     both missed the (legal) `Content-Type:application/grpc` with no space and would have
    #     matched the text appearing inside some other header's value.
    #
    # `MediaType.of` + `Grpc.grpc?` is what the four headless surfaces already use, so this
    # asks the same question the rest of gori answers.
    private def grpc_flow?(detail : Store::FlowDetail) : Bool
      Proxy::H2::Grpc.grpc?(MediaType.of(detail.request_head))
    end

    # A SAML message the REQUEST carries (POST form body or Redirect query) — the only
    # bindings a repeater re-sends in SAML mode. A response-only SAML (an IdP auto-POST
    # form) repeaters as an ordinary request, so it's excluded here.
    private def saml_request_doc(detail : Store::FlowDetail) : Saml::Doc?
      doc = Saml.from_flow(detail.row.target, detail.request_head, detail.request_body,
        detail.response_head, detail.response_body)
      # `projected` too: a chunked / content-encoded body decodes for DISPLAY, but the
      # envelope this tab would edit still holds the wire form, so splicing a re-encoded
      # assertion into it produces a request the origin cannot read. Read-only pane, ordinary
      # raw tab — the same call `Graphql::Op#editable?` makes.
      doc if doc && doc.location != :response && !doc.projected
    end

    # The GraphQL operation a request carries, or nil — drives the split GraphQL repeater
    # (envelope + readable query/variables).
    #
    # EDITABLE ops only, which is now most shapes: a batch, a persisted query and an
    # `application/graphql` document each have their own inverse (`Graphql.recompose_batch` /
    # `_persisted` / `_document`). What is left out is what nothing can write back —
    # multipart, a parse failure, a decode of a chunked/compressed entity — where opening the
    # split editor would offer an edit that only lands as a DIFFERENT request. Those still get
    # the read-only GraphQL pane everywhere it is a display (History detail, `gori run show`,
    # MCP `decoded`) and here they open as an ordinary raw-bytes tab, which sends them exactly.
    private def graphql_op(detail : Store::FlowDetail) : Graphql::Op?
      op = Graphql.from_flow(detail.row.target, detail.request_head, detail.request_body)
      op if op && op.editable?
    end

    # What to say about a GraphQL request that opened as an ORDINARY raw tab. nil for a flow
    # that is not GraphQL at all (the overwhelmingly common case — no note).
    #
    # The read-only shapes send exactly right and are shown decoded everywhere gori merely
    # DISPLAYS them, but the Repeater is where the operator asks "did you see that this is
    # GraphQL?" — and a plain tab with the ordinary status line answers no. It is the same
    # complaint the parse-failure note fixed on the display side: silence about a shape gori
    # recognised is byte-identical to not having recognised it.
    private def graphql_raw_note(detail : Store::FlowDetail) : String?
      op = Graphql.from_flow(detail.row.target, detail.request_head, detail.request_body)
      return nil if op.nil? || op.editable?
      return "graphql: parse failed (#{op.note}) — sending the bytes as captured · " if op.form.invalid?
      # `projected` first: naming the FORM would say "graphql json", which reads as "gori has
      # no editor for a JSON envelope" — the true reason is that the pane is a decode of a body
      # the envelope still carries compressed or chunked.
      return "graphql #{op.form.to_s.downcase} (decoded from the chunked/compressed body — read-only) · " if op.projected
      # The same trap one level down, for a batch carrying a persisted element: the FORM is
      # editable and this op is not, so "graphql batch" alone would read as "gori cannot edit
      # a batch" when ordinarily it can (`Op#lossy`).
      return "graphql batch with a persisted operation: no one pane inverts both, sending the bytes as captured · " if op.lossy
      "graphql #{op.form.to_s.downcase}: no faithful re-encode, sending the bytes as captured · "
    end

    # ^T is context-sensitive: a decode tab or WS tab toggles the envelope/decoded split;
    # otherwise it drops a single § marker at the cursor (Fuzzer parity — the direct-marker
    # keystroke; wrap a value in §…§ to give it an inline Decoder chain, applied on send).
    def repeater_toggle_decoded : Nil
      view = current_view
      return @host.status("no repeater open") unless view
      # With the RESPONSE pane focused on a WebSocket tab, ^T toggles THAT column's two cards
      # (handshake response ⇄ transcript) instead of the request's. Same key, same gesture —
      # "switch the card I am reading" — on whichever column has focus; this method has been
      # context-sensitive since it was written, and the response column is the third context.
      if view.ws_mode? && view.focus == :response
        pane = view.toggle_resp_pane
        @host.status(pane == :handshake ? "reading the handshake response (101 head)" : "reading the message transcript")
        return
      end
      if view.decode_mode? || view.ws_mode?
        @host.request_focus(:body)
        view.focus_pane(:request)
        pane = view.toggle_req_pane
        if view.ws_mode?
          @host.status(pane == :decoded ? "editing messages (one per line)" : "editing handshake request headers")
        else
          @host.status(pane == :decoded ? "editing the decoded payload — edits re-encode into the request on #{send_key} send" : "editing the request envelope (headers · target · params)")
        end
      else
        @host.status(view.insert_marker)
      end
    end

    # ^Y: focus the CHAIN pane for the marker under the cursor (again = save + back).
    def repeater_focus_chain_pane : Nil
      return unless view = current_view
      if view.chain_pane_active?
        view.commit_chain_pane
        # A refused save already said so; "chain saved" would paint over it.
        @host.status("chain saved") if save_current_repeater
      else
        msg = view.focus_chain_pane
        @host.status(msg) if msg
      end
    end

    # `^X`: the hex of the pane that has focus — hex-edit in the request pane, the hex dump in
    # the response pane (`repeater_toggle_resp_hex`, which `Z x` there runs too, #1295).
    # Every view this tab makes reads its border chips' menu letters from the session's
    # registry (`RepeaterView#menu_registry`, #1295), so they are built in one place.
    private def new_view : RepeaterView
      RepeaterView.new.tap(&.menu_registry = @host.session.registry)
    end

    # An arrival toast is read while the editor is still in READ, where a typed letter is a
    # command: it names the key into INSERT, not "type to edit".
    private def edit_keys : String
      keys(EditorPane::INSERT_KEYS)
    end

    # Keep flow summaries and other captured text out of the key template.
    private def send_key : String
      shortcut_label("repeater.send")
    end

    private def hex_key : String
      Shortcut.direct(@host.session.registry, "repeater.toggle-hex") || "Hex edit"
    end

    # A menu path in a status or hint strip, compact like the chips (`␣Pf`).
    private def chip(id : String) : String
      Hotkeys.menu_chip(@host.session.registry, id)
    end

    def repeater_toggle_hex : Nil
      return unless view = current_view
      return repeater_toggle_resp_hex if view.focus == :response
      if view.grpc_mode?
        # A unary gRPC call hex-edits its message PAYLOAD; a 0- or multi-message body has no
        # unambiguous single payload to edit. What happens to the length prefix in front of
        # that payload is ` FRAME `'s answer, not this one — so the toast reads the toggle
        # rather than promising the recompute it used to be fused with.
        if !view.grpc_reframable?
          @host.status("gRPC hex edit needs a single-message body (this call has #{view.grpc_msg_count}) — sent verbatim")
        elsif view.focus == :request
          # FIELDS and hex are two editors over the same payload; entering one leaves the
          # other rather than stacking two authoritative buffers over one slice.
          view.exit_grpc_fields if view.grpc_fields?
          on = view.toggle_request_hex
          framing = view.grpc_reframe? ? "length prefix recomputed on send" : "captured length prefix kept (#{chip("repeater.toggle-grpc-reframe")} to reframe)"
          @host.status(on ? "gRPC payload hex: on — #{framing} (Esc to exit)" : "gRPC payload hex: off")
        else
          @host.status("hex edit applies to the REQUEST pane — ↹ to it")
        end
      elsif view.field_list_mode?
        @host.status("hex edit not available here — write an octet as a JSON escape (\\u0000), or a binary body as body_base64")
      elsif view.ws_mode? || view.decode_mode?
        msg = view.ws_mode? ? "edit WS messages as text" : "edit the envelope as text + the decoded payload below; it is re-encoded on send"
        @host.status("hex edit not available here — #{msg}")
      elsif view.focus == :request
        on = view.toggle_request_hex
        @host.status(on ? "hex edit: on — sends exact bytes (Esc to exit; not text-safe)" : "hex edit: off#{hex_exit_note(view)}")
      else
        @host.status("hex edit applies to the REQUEST or RESPONSE pane — ↹ to one")
      end
    end

    # What leaving the REQUEST hex buffer adds to its toast: the Content-Length auto-CL resynced
    # on the way back to text, if any. Shared by `^X` and `esc`, the exit most operators take —
    # the resync redraws one number in the head, and a deliberate mismatch built in hex should
    # not be corrected without a word (#1426).
    private def hex_exit_note(view : RepeaterView) : String
      return "" unless cl = view.hex_exit_resync
      " — Content-Length #{cl[0]} → #{cl[1]} to match the body (#{chip("repeater.toggle-auto-content-length")} off before #{hex_key} keeps a mismatch)"
    end

    # The response pane's hex dump: `Z x` there, and `^X` (above). A transcript pane never
    # renders the dump — `render_response` returns at its own branch long before the `@resp_hex`
    # one — so on a WebSocket or gRPC transcript the flag would describe a pane nobody
    # can see; refuse it there rather than set it, and say why.
    def repeater_toggle_resp_hex : Nil
      return unless (view = current_view) && view.focus == :response
      if kind = (view.ws_mode? ? "WebSocket" : view.grpc_mode? ? "gRPC" : nil)
        @host.status("no hex dump for a #{kind} transcript — the pane shows messages, not one byte stream")
      else
        view.toggle_resp_hex
        @host.status(view.resp_hex? ? "response hex dump: on — raw bytes (#{shortcut_label("repeater.toggle-resp-hex")} to exit)" : "response hex dump: off")
      end
    end

    # `␣Pf` — the schema-typed FIELDS form over a unary gRPC payload (#828). Each refusal
    # names the thing that is missing, because "no descriptor set loaded", "this rpc is not
    # in the one that is" and "this call is not unary" have three different fixes and only
    # the operator can tell which one they are looking at.
    def repeater_toggle_grpc_fields : Nil
      return unless view = current_view
      unless view.grpc_mode?
        @host.status("the gRPC field editor (#{chip("repeater.toggle-grpc-fields")}) applies to a gRPC tab")
        return
      end
      unless view.focus == :request
        @host.status("the gRPC field editor (#{chip("repeater.toggle-grpc-fields")}) applies to the REQUEST pane — ↹ to it")
        return
      end
      if view.grpc_fields?
        view.toggle_grpc_fields
        @host.status("gRPC fields: off — back to the head/metadata editor")
        return
      end
      unless view.grpc_reframable?
        @host.status("the gRPC field editor needs a single-message body (this call has #{view.grpc_msg_count}) — sent verbatim")
        return
      end
      if view.grpc_field_binding.nil?
        @host.status("no .proto for #{view.grpc_method_target} — #{Gori::Protobuf::Schemas.status} · Project → Proto schema · #{hex_key} edits the bytes")
        return
      end
      view.toggle_grpc_fields
      framing = view.grpc_reframe? ? "length prefix recomputed on send" : "captured length prefix kept (#{chip("repeater.toggle-grpc-reframe")} to reframe)"
      @host.status("gRPC fields: on — ↑/↓ pick · ↵ edit · #{framing} (#{chip("repeater.toggle-grpc-fields")}/esc exit)")
    end

    def repeater_toggle_auto_content_length : Nil
      return unless view = current_view
      if view.request_hex?
        @host.status("auto Content-Length disabled in hex edit")
      elsif view.field_list_mode?
        @host.status("auto Content-Length does not apply — content-length is a field in the list, sent as written")
      else
        on = view.toggle_auto_content_length
        @host.status(on ? "auto Content-Length: on" : "auto Content-Length: off")
      end
    end

    # Flip which engine the next ^R dials, overriding the captured protocol.
    #
    # Two states on an ordinary tab (HTTP/1.1 ⇄ HTTP/2); THREE on one holding a WebSocket
    # handshake — WS → HTTP/1.1 → HTTP/2 → WS. `WsEngine`, `Engine` and `H2Engine` are three
    # transports, and this key has always meant "the operator overrides the detected one", so
    # the WS case belongs on it rather than on a key of its own.
    #
    # It used to answer "transport is fixed for WebSocket flows" and stop there. It is not
    # fixed: a handshake is an ordinary HTTP request, and refusing here was what made "is this
    # endpoint reachable without an Upgrade, and what does it answer?" unaskable in the tab
    # that had the request in it. gRPC keeps the refusal — that one IS intrinsic (it rides h2
    # by specification, and the tab's framed body has no h1 form).
    def repeater_toggle_http2 : Nil
      return unless view = current_view
      if view.grpc_mode?
        @host.status("transport is fixed for gRPC flows (h2 by specification)")
      elsif view.field_list_mode?
        toggle_field_list_transport(view)
      elsif view.ws_content?
        # A transport flip can leave WS mode (WS → HTTP/1.1 / h2), after which a live session's
        # socket no longer matches the tab and the Live session toggle can no longer reach it
        # (#1630). Close it and disarm keep-open so the status stops being overwritten.
        if view.ws_connected?
          view.toggle_ws_keep_open if view.ws_keep_open?
          ws_session_disconnect(view)
        end
        @host.status(view.cycle_ws_transport)
      else
        view.toggle_http2
        @host.status(view.transport_status)
      end
    end

    # Why minimize cannot dial this tab's target, or nil. Minimize dials `Fuzz::Sender` itself,
    # so the HTTP/3 refusal `Plan.build` gives a send is asked here too: a cleartext target, or a
    # build without QUIC (#825).
    private def minimize_target_refusal(view : RepeaterView, scheme : String, host : String) : String?
      return "repeater: invalid target — use scheme://host[:port]/path" if host.empty?
      return nil unless view.http3?
      Repeater::H3Engine.plan_refusal(scheme).try { |why| "minimize: #{Fmt.h3_refusal(why)}" }
    end

    # Protocol… → HTTP/3 (#825): put the tab on HTTP/3 or back on HTTP/1.1, turning HTTP/2 off
    # on the way in. No chord: `^V` keeps its h1 ⇄ h2 meaning. Refused where the transport is
    # not the operator's to pick, and on a build without the QUIC stack, each with the reason.
    def repeater_toggle_http3 : Nil
      return unless view = current_view
      if view.grpc_mode?
        @host.status("transport is fixed for gRPC flows (h2 by specification)")
      elsif view.field_list_mode?
        toggle_field_list_transport(view)
      elsif view.ws_content?
        @host.status("HTTP/3 is not available on a WebSocket tab — gori has no WebSocket-over-HTTP/3 client (RFC 9220)")
      elsif !view.http3? && (why = Proxy::Quic.unavailable_reason)
        @host.status(Fmt.h3_refusal(why))
      else
        view.toggle_http3
        @host.status(view.transport_status + h3_target_note(view.http3?, view.parse_target[0]))
      end
    end

    # A field list has no HTTP/1.1 form, so both transport rows move it between the other two.
    private def toggle_field_list_transport(view : RepeaterView) : Nil
      if !view.http3? && (why = Proxy::Quic.unavailable_reason)
        @host.status(Fmt.h3_refusal(why))
        return
      end
      view.toggle_field_list_transport
      @host.status(view.transport_status + h3_target_note(view.http3?, view.parse_target[0]))
    end

    # Turning HTTP/3 on over an http:// target is allowed — the target may be edited next — but
    # the status says what the send would refuse, so the operator meets it here and not there.
    def self.h3_target_note(http3 : Bool, scheme : String) : String
      http3 && scheme.downcase == "http" ? " — the target needs https" : ""
    end

    private def h3_target_note(http3 : Bool, scheme : String) : String
      RepeaterController.h3_target_note(http3, scheme)
    end

    # Send the handshake's OWN `Sec-WebSocket-Key` rather than a fresh one.
    #
    # Off is the default and stays it: a replayed handshake that reuses a captured key looks
    # to a server exactly like the replay a repeater guard is watching for. But the editor
    # SHOWS a key line that gori was silently dropping and re-appending at the end of the
    # block, so the key on the wire was never the key in the pane, header order was not the
    # operator's, and an absent / short / duplicated / non-base64 key — the handshake tests —
    # could not be sent at all.
    def repeater_toggle_ws_deflate : Nil
      return unless view = current_view
      return unless view.ws_mode?
      view.ws_deflate = !view.ws_deflate?
      @host.status("scripted WebSocket compression: #{view.ws_deflate? ? "on" : "off"} (this tab only)")
    end

    def repeater_toggle_ws_key : Nil
      return unless view = current_view
      unless view.ws_mode?
        @host.status("Sec-WebSocket-Key reuse applies to a WebSocket handshake only")
        return
      end
      on = view.toggle_ws_keep_key
      @host.status(on ? "Sec-WebSocket-Key: sending the one in the editor (accept verification degrades to a note)" \
                         : "Sec-WebSocket-Key: regenerated per send (the key in the editor is not the one on the wire)")
    end

    # Recompute the gRPC 5-byte length prefix over the payload being sent, or leave the
    # captured one in front of it.
    #
    # ON is this tab's default and the OPPOSITE of `gori run repeater send` / MCP
    # `send_request` (DESIGN.md §7): the tab's whole reason to exist is that `^X` produces a
    # well-formed unary message, and a stale prefix after a hex edit is the trap it avoids.
    # Turning it OFF is how an operator asks for the headless behaviour — a length prefix that
    # disagrees with its payload, which is a standard gRPC parser test.
    def repeater_toggle_grpc_reframe : Nil
      return unless view = current_view
      unless view.grpc_mode?
        @host.status("gRPC reframe applies to a gRPC tab only")
        return
      end
      unless view.grpc_reframable?
        # Not a refusal of the toggle so much as a report that there is nothing for it to do:
        # `Grpc.reframe` declines a 0-/multi-message body outright, and so does this tab.
        @host.status("gRPC reframe needs a UNARY message (this body has #{view.grpc_msg_count}) — sent verbatim")
        return
      end
      on = view.toggle_grpc_reframe
      @host.status(on ? "gRPC reframe: on — the 5-byte length prefix follows the payload" \
                         : "gRPC reframe: off — sending the captured length prefix (stale after a hex edit)")
    end

    # `␣Pt` — cycle this tab's TLS fingerprint override (#844).
    #
    # The status line carries the honesty clause every other surface carries: #822 documents
    # these presets as APPROXIMATIONS, and a chip that reads `chrome` is exactly the place an
    # operator would otherwise conclude gori is sending Chrome's ClientHello. It also names the
    # one condition under which the choice does nothing (a plaintext target), rather than
    # leaving the muted chip to be noticed.
    def repeater_cycle_tls_preset : Nil
      return unless view = current_view
      name = view.cycle_tls_preset # marks the tab dirty; the save-on-leave path persists it
      if name.nil?
        @host.status("TLS fingerprint: none — this tab uses the destination's outbound_tls policy")
      elsif view.tls_preset_live?
        @host.status("TLS fingerprint: #{name} — this tab only; an approximation of that client's " \
                     "hello (`gori settings tls-fingerprint HOST --preset #{name}` prints the JA3/JA4)")
      else
        @host.status("TLS fingerprint: #{name} — set, but this target is not https, so no ClientHello is sent")
      end
    end

    def repeater_pretty_request : Nil
      return unless view = current_view
      if err = view.pretty_print_request
        @host.status(err)
      else
        @host.status("pretty-printed request body")
      end
    end

    def repeater_graphql_introspection(legacy : Bool) : Nil
      return unless view = current_view
      @host.status(view.insert_graphql_introspection(legacy))
    end

    # The default copy count for a GraphQL multiply. The operator trims the N-copy body in
    # the editor. Below `Graphql::MAX_BODY` for any ordinary operation.
    GRAPHQL_MULTIPLY_COUNT = 100

    def repeater_graphql_multiply(alias_form : Bool) : Nil
      return unless view = current_view
      form = alias_form ? Graphql::MultiplyForm::Alias : Graphql::MultiplyForm::Batch
      @host.status(view.insert_graphql_multiply(GRAPHQL_MULTIPLY_COUNT, form))
    end

    # `repeater.change-method` / `repeater.body-to-*`: one undoable rewrite of the draft, or the
    # refusal on the status line with nothing changed (`RepeaterView#transform_request`).
    def repeater_change_method : Nil
      return unless view = current_view
      @host.status(view.transform_request(change_method: true))
    end

    def repeater_convert_body(to : Repeater::Transform::Encoding) : Nil
      return unless view = current_view
      @host.status(view.transform_request(body_as: to))
    end

    def repeater_auto_mark : Nil
      return unless view = current_view
      @host.status(keys(view.auto_mark))
    end

    def repeater_mark_word : Nil
      return unless view = current_view
      @host.status(view.mark_word)
    end

    def repeater_insert_marker : Nil
      return unless view = current_view
      @host.status(view.insert_marker)
    end

    def handle_click(rect : Rect, mx : Int32, my : Int32) : Bool
      body = body_rect_below_filter(rect) # below the strip + filter bar (shared with render)
      return true unless v = current_view
      # Border chips/badges consume the click (no caret move) — same toggles as keys.
      if chip = v.chrome_hit(body, mx, my)
        save_current_repeater
        @host.focus_body
        apply_chrome_click(v, chip)
        return true
      end
      if pane = v.pane_at(body, mx, my)
        save_current_repeater
        v.focus_pane(pane)
        @host.focus_body
        case pane
        when :request
          v.request_click_to_cursor(body, mx, my)
        when :target
          v.target_click_to_cursor(body, mx, my)
        when :response
          v.resp_click_to_cursor(body, mx, my)
        end
      end
      true
    end

    # Map a RepeaterView#chrome_hit id onto the same controller methods keyboard verbs use
    # (toasts, guards for hex, host-level pretty).
    private def apply_chrome_click(view : RepeaterView, chip : Symbol) : Nil
      case chip
      when :diff
        view.focus_pane(:response)
        view.toggle_resp_mode
      when :hex
        view.focus_pane(:response)
        view.toggle_resp_hex
      when :pretty
        view.focus_pane(:response)
        @host.toggle_pretty
      when :unicode
        view.focus_pane(:response)
        view.toggle_unicode_decoding
      when :cl
        view.focus_pane(:request)
        repeater_toggle_auto_content_length
      when :pretty_req
        view.focus_pane(:request)
        repeater_pretty_request
      when :req_hex
        view.focus_pane(:request)
        repeater_toggle_hex
      when :ws_key
        view.focus_pane(:request)
        repeater_toggle_ws_key
      when :grpc_reframe
        view.focus_pane(:request)
        repeater_toggle_grpc_reframe
      when :grpc_fields
        view.focus_pane(:request)
        repeater_toggle_grpc_fields
      when :transport
        # No `focus_pane`: the chip sits on the TARGET band but the choice belongs to the whole
        # tab, and `cycle_ws_transport` already re-seats the request/response sub-panes it
        # invalidates. Moving focus here would yank the caret out of whatever pane was being
        # edited — the key (`^V`) doesn't, and the click should not differ.
        repeater_toggle_http2 # cycles WS→h1→h2 on a handshake tab, flips h1⇄h2 elsewhere
      when :tls_preset
        # No `focus_pane`, for the same reason `:transport` gives: the fingerprint belongs to
        # the tab, not to a pane, and the `␣Pt` key does not move the caret either.
        repeater_cycle_tls_preset
      when :mark
        # The chord the badge names, doing what the chord does. It used to read `^K` — a
        # legacy key bound to nothing anywhere in the app, echoed by two hint strings — while
        # the marker an operator actually places comes from `^T` (repeater.toggle-decoded,
        # which on an ordinary request inserts a § at the cursor). A badge advertising a dead
        # key is worse than a badge with no key on it.
        view.focus_pane(:request)
        repeater_toggle_decoded
      when :send
        view.focus_pane(:request)
        repeater_send
      when :mode
        view.focus_pane(:request)
        if view.request_insert?
          view.exit_request_insert!
        else
          view.enter_request_insert!
        end
      when :target_mode
        view.focus_pane(:target)
        if view.target_insert?
          view.exit_target_insert!
        else
          view.enter_target_insert!
        end
      end
    end

    # The wheel with the pointer position: a split request column (WS handshake + messages, a
    # decode tab's envelope + payload) scrolls the sub-pane UNDER the cursor rather than the
    # one holding the caret. Everything else — including the whole response column — keeps the
    # coordinate-free behaviour, so this is the split's fix and nothing else's change.
    def handle_wheel_at(step : Int32, mx : Int32, my : Int32, rect : Rect) : Bool
      v = current_view
      return true unless v
      body = body_rect_below_filter(rect)
      if v.focus == :request && v.pane_at(body, mx, my) == :request
        v.request_scroll_view_at(step, body, mx, my)
        return true
      end
      handle_wheel(step)
    end

    # PageUp/PageDown/Home/End that `handle_body_key` did NOT claim: the response pane's hex
    # dump (no lines, so `resp_line_edge` declines), bare or ⌃/⌥-modified. Both mean "move
    # the dump" — the twin of the `history_controller.scroll_detail(delta)` fallthrough the
    # Runner does for the History detail overlay. Navigable text never gets here: its bare
    # keys are `handle_repeater_response`'s and its modified ones `response_buffer_motion`'s.
    #
    # The `:response` guard is the mechanism, not a comment: it is what keeps this from moving
    # a pane the operator is not in. The request and target panes do consume these keys
    # themselves (`handle_repeater_request_read` / `edit_motion_key` in both modes, and a
    # single-line target has no page to turn), but the guard holds even where they do not —
    # including the CHAIN pane, which `chain_pane_active?` scopes to `:request` anyway.
    def body_scroll(delta : Int32) : Bool
      v = current_view
      return false unless v && v.focus == :response
      v.scroll(delta)
      true
    end

    # ⌃/⌥ + Home/End/PgUp/PgDn over the response's navigable text: the caret to the card's
    # first or last line (`resp_buffer_edge`, the request editor's `to_buffer_start`/`_end`)
    # or a page, ⇧ extending — the request pane's `editing_motion?` claim, on this side.
    #
    # These used to defer with every other modified chord and reach `body_scroll`, which only
    # moved the viewport: ⌃End drew the last line at the TOP with blanks below, and the next
    # arrow — stepping from the caret still on line 1 — snapped the view back (#1425). Caret
    # logic there cannot be right either: the shell hands it a signed delta, so ⇧ is gone and
    # ⌃⇧End would DROP the selection it was pressed to extend.
    #
    # Safe against the keymap for the reason `editing_motion?` gives: `Verb::Chord` parses no
    # named key, so none of these can be a binding. The hex dump is not claimed and keeps the
    # shell's buffer jump.
    private def response_buffer_motion?(ev : Termisu::Event::Key, view : RepeaterView) : Bool
      return false unless (ev.ctrl? || ev.alt?) && view.resp_navigable?
      key = ev.key
      key.home? || key.end? || key.page_up? || key.page_down?
    end

    private def response_buffer_motion(ev : Termisu::Event::Key, view : RepeaterView) : Bool
      key = ev.key
      selecting = ev.shift?
      return view.resp_buffer_edge(-1, selecting: selecting) if key.home?
      return view.resp_buffer_edge(1, selecting: selecting) if key.end?
      page = key.page_up? ? -view.resp_page_rows : view.resp_page_rows
      view.resp_move(page, 0, selecting: selecting)
      true
    end

    def handle_wheel(step : Int32) : Bool
      v = current_view
      return true unless v
      case v.focus
      when :response
        v.resp_navigable? ? v.resp_scroll_view(step) : v.scroll(step)
      when :request
        # INS scrolls like NOR. It is the same pane showing the same text and the wheel is
        # not an editing gesture — the operator who presses `i` has not asked to give up
        # scrolling. That is now the rule for EVERY TextArea-backed pane in the tree, not
        # just the ones that happened to have it: this claim named "Notes, the Decoder input"
        # as already correct, and the Decoder input was in fact gated on
        # `InputMode::Read` — as were the JWT input, the Fuzzer template
        # (`FuzzerView#template_scroll_view`) and the Intercept held-message editor
        # (`InterceptView#scroll_detail_pane`). All four dropped the mode test; a new pane
        # that reads the MODE to decide whether the wheel works is re-introducing this bug.
        # The `unless v.request_insert?` that stood here was one of TWO guards on this path;
        # the other is inside `RepeaterView#request_scroll_view`, so neither is sufficient on
        # its own and dropping this one is half the fix (see the report / that method).
        v.request_scroll_view(step)
      end
      true
    end

    def set_preedit(text : String) : Bool
      current_view.try do |v|
        next unless v.pane_insert?(v.focus)
        if v.grpc_fields_editing?
          v.grpc_field_set_preedit(text) # composing into the FIELDS value field
        else
          v.set_preedit(text) unless v.request_hex?
        end
      end
      true
    end

    def repeater_read_mode? : Bool
      v = current_view
      return false unless v
      case v.focus
      when :request  then !v.pane_insert?(:request)
      when :target   then !v.pane_insert?(:target)
      when :response then true
      else                false
      end
    end

    # The "copy as X" menu for the focused pane: {picker title, options}. The RESPONSE
    # pane offers status+headers/body/raw (or the whole transcript in WS/gRPC mode);
    # the REQUEST and TARGET panes offer url/headers/body/cookies/curl/raw parsed from
    # the request as it'd be sent (env-expanded wire bytes + the resolved target URL),
    # plus wscat when the Repeater is a WebSocket.
    def copy_as_menu : {String, Array(CopyMenu::Option)}
      v = current_view
      return {"COPY AS", [] of CopyMenu::Option} unless v
      # Resolved once per action, off the open project — see `HistoryView#list_copy_as_menu`.
      # A Repeater request is AUTHORED rather than captured, and it is sanitized all the same:
      # the credential in it came from the traffic, and the pane it is copied into (an issue, a
      # report) cannot tell the two apart.
      redactor = Redact::Policy.ambient(@host.session.store)
      if v.focus == :response
        opts, n = repeater_response_options(v, redactor)
        {CopyMenu.sanitized_title("COPY RESPONSE AS", redactor && n), opts}
      else
        opts, n = repeater_request_options(v, redactor)
        {CopyMenu.sanitized_title("COPY REQUEST AS", redactor && n), opts}
      end
    end

    private def repeater_request_options(v : RepeaterView,
                                         redactor : Redact::Matcher?) : {Array(CopyMenu::Option), Int32}
      # Same §…§ `¦chain` refusal as the send path: copying an untransformable request would
      # hand the operator a curl/raw command that sends the raw value — refuse it too.
      #
      # And it RUNS a `¦chain` hook, unlike every drawing path (#818): what this produces is a
      # command line that must reproduce the send, and one built on the value BEFORE the hook
      # would not. Copying is asking for the bytes of a send, not looking at a pane — the same
      # reading `comparer_slot` takes, which is compared against a real response.
      wire = begin
        String.new(v.request_bytes)
      rescue ex : Fuzz::ChainError
        @host.status("repeater: #{chain_refusal(ex)}")
        return {[] of CopyMenu::Option, 0}
      end
      target = Env.expand(v.target)
      ws_messages = if v.ws_mode?
                      # Not `.scrub`: `CopyMenu.wscat_command` writes each message through
                      # `shell_quote`, which is already byte-safe (see its comment) — scrubbing
                      # here first corrupted a binary out-frame into a `wscat -x` command that
                      # does not reproduce what gori actually sent, the same defect a round-7
                      # fixer closed for "Copy as cURL"'s `--data-raw`.
                      v.ws_out_messages.map { |message| String.new(message.payload) }
                    end
      count = 0
      if m = redactor
        wire, result, _ = Redact::Wire.wire(wire, m)
        count += result.count
        # A frame payload is an entity with no head of its own, so it goes through the body
        # engine directly (`Matcher#value`): a WebSocket login frame carries the same
        # credential the HTTP one did, and the wscat row would otherwise put it on the
        # clipboard untouched.
        ws_messages = ws_messages.try &.map do |message|
          out = m.value(message)
          count += out.count
          out.text
        end
      end
      {CopyMenu.request_options(wire, target, websocket_messages: ws_messages), count}
    end

    private def repeater_response_options(v : RepeaterView,
                                          redactor : Redact::Matcher?) : {Array(CopyMenu::Option), Int32}
      if parts = v.response_parts
        head, body = parts
        count = 0
        if m = redactor
          clean = Redact::Wire.message(head.to_slice, body.to_slice, m)
          head = String.new(clean.head)
          body = String.new(clean.body || Bytes.empty)
          count = clean.count
        end
        {CopyMenu.response_options(head, body), count}
      else
        # WS/gRPC transcript (or no HTTP head+body to split) — offer the rendered pane. The
        # transcript is gori's own rendering rather than one entity, so it goes through the
        # text pass whole; there is no head here to say what any of it is.
        text = v.resp_copy_all_text
        count = 0
        if (m = redactor) && !text.empty?
          out = m.value(text)
          text = out.text
          count = out.count
        end
        {text.empty? ? [] of CopyMenu::Option : [CopyMenu::Option.new("Raw response", 'r', text)], count}
      end
    end

    def commit : Bool
      save_current_repeater
    end

    # --- mouse drag + double-click (see TabController#supports_drag?) ---
    # Motion with the button held. No focus/save side effects: the press that started the
    # drag already did those, and re-running them per motion event would save the tab dozens
    # of times while the pointer moves.
    def handle_drag(rect : Rect, mx : Int32, my : Int32) : Nil
      return unless v = current_view
      body = body_rect_below_filter(rect)
      case v.focus
      when :request  then v.request_drag_to_cursor(body, mx, my)
      when :response then v.resp_drag_to_cursor(body, mx, my)
        # The TARGET row is a single-line READ field with a caret, an anchor and a painted
        # band (LineFieldRead) — everything a drag needs. It was missing from both pointer
        # arms, so the one field an operator most often wants to copy a slice out of (the
        # URL) had ⇧←/→ and nothing the mouse could do.
      when :target then v.target_drag_to_cursor(body, mx, my)
      end
    end

    # Double-click selects the word under the pointer. Answers false on whitespace / a chip /
    # a pane with no word there, leaving the first click's caret placement standing.
    def handle_double_click(rect : Rect, mx : Int32, my : Int32) : Bool
      return false unless v = current_view
      body = body_rect_below_filter(rect)
      return false if v.chrome_hit(body, mx, my) # a border badge is a button, not text
      case v.focus
      # All three spread from the caret the press placed rather than hit-testing again — see
      # the view.
      when :request  then v.request_select_word
      when :response then v.resp_select_word
      when :target   then v.target_select_word
      else                false
      end
    end

    # --- bracketed paste, in bulk (see TabController#accepts_bulk_paste?) ---
    # The plain-text request editor in INSERT mode only. Hex edit frames its own bytes, the
    # TARGET/SNI rows are single-line fields with their own insert path, and READ mode has no
    # caret to paste at — all three keep the per-keystroke delivery they already handle.
    #
    # The CHAIN pane is excluded for the same reason. A clipboard carrying a `§`/`¦` is
    # excluded too, but that decision belongs to `RepeaterView#edit_paste` (it can see the
    # text): `edit_insert` asks `Fuzz::Template.insert_breaks_marker?` about every typed
    # delimiter and escapes it so a paste cannot silently nest one marker inside another, and
    # a bulk splice cannot ask that per character. Refusing there sends the paste back to the
    # keystroke path with its guards intact — see `Runner#flush_bulk_paste`.
    def accepts_bulk_paste? : Bool
      v = current_view
      return false unless v
      v.request_text_editing? && !v.chain_pane_active? && v.pane_drawn?(:request) # the per-key replay is gated (#1421)
    end

    def paste_text(text : String) : Bool
      return false unless accepts_bulk_paste?
      current_view.try(&.edit_paste(text)) || false
    end

    # --- editor $ENV autocomplete + tab-as-text (request pane in insert mode) ---
    # The CHAIN sub-pane owns Tab while it's focused (like a text editor), so ↹ accepts its
    # converter suggestion (parity with ↵) instead of the focus ring stealing Tab to switch
    # panes. Its own converter popup handles ↑/↓/↵/Esc via handle_chain_pane_key already.
    def editor_completing? : Bool
      v = current_view
      return false unless v
      return false if v.chain_pane_active? # CHAIN popup is routed via editor_captures_tab?/handle_editor_tab
      v.request_env_completing?
    end

    def handle_editor_complete_key(ev : Termisu::Event::Key) : Bool
      current_view.try(&.handle_request_env_complete_key(ev)) || false
    end

    def editor_captures_tab? : Bool
      v = current_view
      return false unless v
      v.chain_pane_active? || v.request_text_editing?
    end

    def handle_editor_tab(ev : Termisu::Event::Key) : Bool
      v = current_view
      return false unless v
      if v.chain_pane_active?
        v.handle_chain_pane_key(ev) # popup open → accept the suggestion (like ↵); closed → commit + leave
        return true
      end
      return false unless v.request_text_editing?
      v.request_tab_insert
      true
    end

    # --- focus ring (target ◂▸ request ◂▸ response, within the active sub-tab) ---
    def pane_advance(dir : Int32) : Bool
      current_view.try(&.pane_advance(dir)) || false
    end

    def focus_first : Nil
      current_view.try(&.focus_first)
    end

    def focus_last : Nil
      current_view.try(&.focus_last)
    end

    def insert_key_refusal : String?
      return nil unless (v = current_view) && v.focus == :response
      "the response is read-only — i edits the REQUEST (↹ up); intercept toggles from the tab bar"
    end

    # --- Verb::Scope::Editor (the REQUEST and TARGET panes; the response is read-only) ---
    # The response deliberately stays OUT: it is a `ReadPane`, `i` is refused on it above, and
    # keeping it out of the Editor scope is what lets `↵` mean INSERT in the request and SEND
    # in the response with two ordinary chords instead of the hand-rolled arms that used to be
    # here (KEY_AUDIT §1.4).
    def editor_pane? : Bool
      return false unless v = current_view
      v.focus == :request || v.focus == :target
    end

    def editor_enter_insert : Bool
      return false unless v = current_view
      case v.focus
      when :request then v.enter_request_insert!
      when :target  then v.enter_target_insert!
      else               return false
      end
      true
    end

    # One column right, then INSERT. The read cursor writes its position back to the editor
    # caret (`TextReadState#apply`), so the step is what INS resumes from.
    def editor_append_insert : Bool
      return false unless v = current_view
      case v.focus
      when :request
        v.request_read_move(0, 1)
        v.enter_request_insert!(1)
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
      when :request then v.exit_request_insert!
      when :target  then v.exit_target_insert!
      else               return false
      end
      true
    end

    # Request only: the target is a one-line field, with nothing to encode in place.
    def selection_edit : SelectionEdit?
      current_view.try(&.selection_edit)
    end

    def editor_undo(redo : Bool = false) : Bool
      return false unless v = current_view
      v.focus == :target ? v.target_undo(redo) : v.edit_undo(redo)
    end

    def editor_to_top : Bool
      editor_read_edge(-1)
    end

    def editor_to_bottom : Bool
      editor_read_edge(1)
    end

    # The target is a single line, so it has no buffer edge to jump to and says so by
    # returning false rather than pretending the key did something.
    private def editor_read_edge(dir : Int32) : Bool
      return false unless (v = current_view) && v.focus == :request
      v.request_read_to_edge(dir)
      true
    end

    # --- sub-tab nav (the shell's shared strip machinery drives these for Repeater) ---
    # Move the active sub-tab by ±1 (strip ←/→) among the VISIBLE (filtered) chips, so
    # h/l walks exactly the chips shown; clamped, no wrap, saving the outgoing tab first.
    def move_subtab(dir : Int32) : Nil
      return unless target = step_visible(@current_repeater_idx, dir)
      save_current_repeater
      @current_repeater_idx = target
      refresh_evidence_marker
    end

    # Jump to an absolute sub-tab index (^1-9 on the strip, a strip click, or a picked
    # search result) and STAY on the strip. A jump to a filtered-out tab drops the
    # filter so the target is actually visible (chip numbers are absolute, so ^N by the
    # number shown always lands right).
    def jump_subtab(idx : Int32) : Nil
      return unless 0 <= idx < @repeaters.size
      clear_subtab_filter if (h = subtab_hidden) && h.includes?(idx)
      return if idx == @current_repeater_idx
      save_current_repeater
      @current_repeater_idx = idx
      refresh_evidence_marker
    end

    # Re-count the CURRENT tab's frozen copies (#1038) — after a freeze made from this tab,
    # on a tab switch, and on the data_version poll so a peer's or an agent's freeze shows
    # without a switch. Current tab only: one indexed COUNT per call, never one per tab.
    def refresh_evidence_marker : Nil
      tab = current_repeater_tab || return
      tab.view.frozen_count = (id = tab.db_id) ? @host.session.store.evidence_count_for(Store::LinkRefKind::Repeater, id) : 0
    end

    # --- rename (the shell's orthogonal rename prompt drives these by VIEW identity) ---
    # Apply the typed name to the captured tab + persist. Re-find by VIEW identity (the
    # reconcile may have reordered/removed it) — gone → no-op, never hits a neighbour.
    def apply_rename(view : RepeaterView, name : String) : Nil
      return unless tab = @repeaters.find(&.view.same?(view))
      view.name = name.strip.presence
      if id = tab.db_id
        unless @host.session.store.set_repeater_name(id, view.name)
          @host.status("rename NOT saved (project busy) — the chip reverts on the next sync")
        end
      end
    end

    # Apply the typed tags to the captured tab + persist. Re-find by VIEW identity (a
    # reconcile may have reordered/removed it) — gone → no-op. Mirrors apply_rename;
    # blank clears every tag. The raw string is normalized (ws/comma split, dedupe).
    #
    # Returns false when `view` is no longer on the strip — a peer closed it while the prompt
    # was open — so the batch toast can count what was tagged rather than what was aimed at.
    def apply_tags(view : RepeaterView, raw : String) : Bool
      return false unless tab = @repeaters.find(&.view.same?(view))
      view.tags = Repeater::Tags.parse(raw)
      if id = tab.db_id
        unless @host.session.store.set_repeater_tags(id, Repeater::Tags.serialize(view.tags))
          @host.status("tags NOT saved (project busy) — the chip reverts on the next sync")
        end
      end
      true
    end

    # Put `view` back to its past send `entry` (#1808) and save it, so the row — `repeater
    # list`, MCP, a peer — holds the restored request beside the response it got. Re-found by
    # VIEW identity like the rename prompt: a peer may have closed the tab while the picker was
    # up. The response is written only once the request is: a rolled-back save would pair the
    # row's OLD request with this response and a digest of the new one.
    def restore_send(view : RepeaterView, entry : RepeaterView::SendEntry) : Nil
      return unless tab = @repeaters.find(&.view.same?(view))
      if reason = view.restore_send(entry)
        return @host.status("past sends: #{reason}")
      end
      return unless save_repeater_tab(tab) # says "NOT saved" itself; the tab stays dirty
      res = entry.result
      if (id = tab.db_id) && res.ok?
        @host.session.store.update_repeater_response(id, res.head, res.body, res.error, res.duration_us,
          incomplete: res.incomplete?, request_sha256: Evidence.request_digest(view.request_text.to_slice))
      end
      @host.status("restored the #{entry.at.to_s("%H:%M:%S")} send — undo in the request brings back the text it replaced (not the target)")
    end

    # --- async (run loop) ---
    # Apply any repeater results that finished since the last tick (the round-trip ran on
    # a background fiber; view state is mutated HERE, on the UI fiber that owns it).
    # Returns true if anything was applied (→ the shell re-runs search + marks dirty).
    # The send toast's note for a response that did not arrive whole. `(stopped)` is kept for
    # a stop someone chose — the operator's, or a cancelled event stream; any other cut names
    # who made it, from the classifier the CLI's sentence and MCP use
    # (`CLI::Run.incomplete_cause`). A whole-read budget used to say "(stopped)" with nobody
    # having pressed stop, and the 8 MiB ceiling a bare "(incomplete)" that read as the server's.
    # Short, because the status row has 59 columns at 80×24.
    def self.cut_note(result : Repeater::Result, stopped : Bool) : String
      return " (stopped)" if stopped || result.bounded == "cancelled"
      return "" unless result.bounded || result.incomplete?
      why = case CLI::Run.incomplete_cause(result, result.timed_out?)
            when :events   then "stopped at the event bound"
            when :time     then "stopped at the time bound"
            when :budget   then "gori's read budget — raise timeout"
            when :cap      then "cut at gori's #{CLI::Run::CAPTURE_MIB} MiB capture cap"
            when :deadline then "origin idle past the read deadline"
            else                "origin closed mid-body"
            end
      " (#{why})"
    end

    def drain_results : Bool
      # Seeded from the inline-refusal flag, not false: a refusal never rides a channel (see
      # #apply_refusal), so this is how the shell learns a response pane changed under it.
      applied = @refusal_applied
      @refusal_applied = false
      while pair = poll(@repeater_results)
        view, result, record_note, sent_digest = pair
        # Drop a result whose sub-tab was closed (^W) mid-flight — applying it would
        # mutate an orphaned view and flash a toast for a gone session.
        next unless tab = @repeaters.find(&.view.same?(view))
        install_result(tab, result, sent_digest)
        stopped = view.result_stopped?
        note = record_note ? " · #{record_note}" : ""
        # A followed redirect's "Cookie not carried", once, on the answer it produced.
        if redirect = view.redirect_note
          view.redirect_note = nil
          note += " · #{redirect}"
        end
        # Rides BOTH arms. On the error arm it is the more useful of the two, but a bare `400`
        # comes back through `ok?` — that is the whole shape #1075 describes — so the success
        # arm is where it actually earns its place.
        head = view.sent_head_unterminated? ? " · #{CLI::Run.unterminated_head_chip}" : ""
        where = result_origin(view)
        if result.ok?
          cut = RepeaterController.cut_note(result, stopped)
          @host.status("sent → #{result.response.try(&.status)} in #{Fmt.dur(result.duration_us)}#{cut}#{evidence_literal_note(view)}#{head}#{note}#{where}", :done)
        elsif stopped
          # A stop is the operator's, not a failure: plain, and kept out of the ring.
          got = result.head.empty? ? "no response" : "partial response kept"
          @host.status("stopped after #{Fmt.dur(result.duration_us)} — #{got}#{note}#{where}")
        else
          @host.status("repeater error: #{result.error}#{head}#{note}#{where}", :error)
        end
        applied = true
      end
      while pair = poll(@ws_results)
        view, result, sent_digest = pair
        next unless tab = @repeaters.find(&.view.same?(view)) # sub-tab closed mid-flight
        view.apply_ws(result)
        # The stored last response follows `answered?`, not `ok?`: a failed re-send must not
        # wipe a good stored handshake, and a 403/426 where the row holds a 101 is exactly the
        # news the row should carry. The PROBE scan stays on `ok?` — it wants a completed
        # exchange. See `WsEngine::Result#answered?`.
        id = tab.db_id
        if id && result.answered?
          @host.session.store.update_repeater_response(id, result.handshake_head, Bytes.empty, result.error, result.duration_us,
            request_sha256: sent_digest)
        end
        if result.ok?
          recv = result.messages.count(&.direction.==("in"))
          @host.status("ws sent: #{recv} received#{result.close_code ? " · closed #{result.close_code}" : ""}#{ws_evidence_literal_note(view)}#{result_origin(view)}", :done)
          # Feed the handshake + captured frames into Probe (WS payload secrets, tech).
          probe_scan_ws_repeater(id, result, tab.flow_id, view) if id
        else
          @host.status("ws repeater error: #{result.error}#{result_origin(view)}", :error)
        end
        applied = true
      end
      while pair = poll(@ws_open_results)
        view, opened, flag = pair
        @ws_connect_flags.reject!(&.same?(flag)) # drop by identity: two cells both [false] are ==
        applied = true
        # The sub-tab was closed mid-connect: close the socket we opened rather than leak it.
        unless @repeaters.find(&.view.same?(view))
          opened.session.try { |s| spawn(name: "gori-ws-close") { s.close rescue nil } }
          next
        end
        view.inflight = false
        if session = opened.session
          if view.ws_keep_open? && view.ws_mode?
            view.begin_ws_session(session, opened.result)
            ws_emit_live_status(view)
          else
            # Keep-open was turned off (or WS mode left) while the dial was in flight (#1630): don't install it.
            # A block parameter, not a local: the `while` shares one local across iterations, so a
            # captured `sess` would close the last session twice and leak the others.
            opened.session.try { |s| spawn(name: "gori-ws-close") { s.close rescue nil } }
            @host.status("connected, but the live session was turned off — disconnected")
          end
        else
          # The handshake failed or the gate refused it — show it like a scripted WS error. Drop a
          # previous (closed) session first: the transcript draws its ring while one is set.
          view.end_ws_session
          view.apply_ws(opened.result)
          @host.status("ws session: #{opened.result.error}#{result_origin(view)}", :error)
        end
      end
      while group = poll(@group_results)
        applied = true if install_group(group[0], group[1])
      end
      while pair = poll(@minimize_events)
        view, msg = pair
        next unless tab = @repeaters.find(&.view.same?(view)) # sub-tab closed mid-run → drop
        case msg
        in Repeater::Minimize::Progress
          if (mj = @minimize_job) && mj[0].same?(view)
            @host.jobs.progress(mj[1], msg.done, msg.total, "#{msg.done}/#{msg.total}")
          end
        in Repeater::Minimize::Report
          apply_minimize_report(tab, msg)
        end
        applied = true
      end
      applied = true if drain_timing
      # Only while the Repeater is on screen: a tick re-parses the stream, and another tab draws
      # none of it. Its next tick there catches up in one render.
      if @host.active_tab == :repeater && (v = current_view) && v.live_tick
        applied = true
        # The first render is where the send became an open stream, so it names the way out.
        @host.status(Hotkeys.expand_menu_paths(@host.session.registry,
          "event stream open · {space:repeater.stop} stops it and keeps the events"), :busy) if v.live_renders == 1
      end
      # A live WebSocket session (#1630) follows the same active-tab, throttled gate: the reader
      # fiber fills the ring regardless, but only the tab in front re-renders the transcript.
      # The status bar refreshes with it (counts + duration).
      if @host.active_tab == :repeater && (v2 = current_view) && v2.ws_live_tick
        applied = true
        ws_emit_live_status(v2)
      end
      applied
    end

    # One HTTP answer in its own tab: the pane, the stored row and the Probe scan. Only a
    # SUCCESSFUL send is stored as the tab's last response (V11): a later failed resend must not
    # wipe a good one.
    private def install_result(tab : RepeaterTab, result : Repeater::Result, sent_digest : String?) : Nil
      tab.view.apply(result)
      return unless (id = tab.db_id) && result.ok?
      @host.session.store.update_repeater_response(id, result.head, result.body, result.error, result.duration_us,
        incomplete: result.incomplete?, request_sha256: sent_digest)
      probe_scan_repeater(id, result.head, result.body, result.duration_us, tab.flow_id, tab.view)
    end

    # A group's answers, each in the tab that sent it, and one line for all of them. Just the
    # facts: how many answered and how many with a 2xx. Whether N distinct 2xx is a finding is
    # the operator's call — in a race where both endpoints should answer 2xx it is not one.
    private def install_group(mode : RepeaterSendCard::Mode,
                              answers : Array({RepeaterView, Repeater::Result, String})) : Bool
      applied = false
      answers.each do |view, result, sent_digest|
        next unless tab = @repeaters.find(&.view.same?(view)) # sub-tab closed mid-flight
        install_result(tab, result, sent_digest)
        applied = true
      end
      return false unless applied
      answered = answers.count { |a| a[1].error.nil? }
      ok2xx = answers.count { |a| a[1].error.nil? && (st = a[1].response.try(&.status)) && 200 <= st < 300 }
      @host.status("#{group_name(mode)}: #{answered}/#{answers.size} answered · #{ok2xx}×2xx",
        answered == answers.size ? :done : :warn)
      applied
    end

    # Apply a finished minimize on the UI fiber: install the trimmed request into the editor
    # (only when it actually removed something), finish the job, and notify. A closed tab is
    # already dropped by the drain, and close_repeater_at finished its job.
    private def apply_minimize_report(tab : RepeaterTab, report : Repeater::Minimize::Report) : Nil
      view = tab.view
      mj = @minimize_job
      if mj && mj[0].same?(view)
        job = mj[1]
        snapshot = mj[2]
        @minimize_job = nil
        @minimize_stop = nil # the run is over; the token has nothing left to stop
      else
        job = nil
        snapshot = nil
      end
      # The run does NOT lock the editor, so the user may have typed into the request while
      # it ran. Only auto-install the trimmed request when the editor still holds the exact
      # bytes the run started from; otherwise skip the overwrite and surface the result so
      # the user's mid-run edits are never silently discarded.
      edited_mid_run = snapshot && view.request_text != snapshot
      if report.applicable? && !edited_mid_run
        view.replace_request(report.minimized_text)
        save_repeater_tab(tab) # persist even if the user switched sub-tabs while it ran
      end
      withheld = report.withheld
      note = if edited_mid_run
               "#{report.note} — request edited meanwhile, not applied"
             elsif withheld
               "not applied: #{withheld}" # first: the status line has no room for both
             else
               report.note
             end
      level = edited_mid_run || withheld || report.aborted ? :warning : (report.removed.empty? ? :info : :success)
      @host.jobs.finish(job, report.aborted ? :error : :done, note) if job
      @host.notifications.push(level, "Minimize: #{note} on #{view.summary}",
        Jobs::Goto.new(:repeater, tab.db_id), source: "minimize")
      @host.status(note)
    end

    # Build a synthetic FlowDetail from the active session's last HTTP send (the request as
    # currently edited + its captured response), for the manual "Run active scan" action. nil
    # when there's no session, no captured HTTP response yet, or the session is WS/gRPC. Mirrors
    # the RepeaterRecord shape probe_scan_repeater builds for the passive path.
    def active_scan_detail : Store::FlowDetail?
      return unless tab = current_repeater_tab
      view = tab.view
      return unless resp = view.last_http_response
      head, body = resp
      rec = Store::RepeaterRecord.new(
        tab.db_id || 0_i64, view.target, view.request_text.to_slice, view.http2?, view.auto_content_length?,
        tab.flow_id, 0, head, body, nil, 0_i64, view.name, view.sni_override, http3: view.http3?)
      Probe.detail_from_repeater(rec)
    rescue
      nil
    end

    # Passive-scan a successful HTTP Repeater send into Probe (mode-gated by the analyzer).
    private def probe_scan_repeater(repeater_id : Int64, head : Bytes, body : Bytes?,
                                    duration_us : Int64, flow_id : Int64?, view : RepeaterView) : Nil
      return if head.empty?
      target, text, http2, auto_cl, sni, http3 = view.sent_request || sent_request_of(view)
      rec = Store::RepeaterRecord.new(
        repeater_id, target, text.to_slice, http2, auto_cl,
        flow_id, 0, head, body, nil, duration_us, view.name, sni, http3: http3)
      return unless detail = Probe.detail_from_repeater(rec, sent_at: Time.utc)
      @host.session.probe.scan_detail(detail, repeater_id: repeater_id)
    rescue
      # Probe must never break the Repeater UX
    end

    # Passive-scan a successful WebSocket Repeater transcript (handshake + text frames).
    private def probe_scan_ws_repeater(repeater_id : Int64, result : Repeater::WsEngine::Result,
                                       flow_id : Int64?, view : RepeaterView) : Nil
      head = result.handshake_head
      return if head.empty?
      target, req_text, _, _, sni, _ = view.sent_request || sent_request_of(view)
      rec = Store::RepeaterRecord.new(
        repeater_id, target, req_text.to_slice, false, false,
        flow_id, 0, head, Bytes.empty, nil, result.duration_us, view.name, sni)
      return unless detail = Probe.detail_from_repeater(rec, sent_at: Time.utc)
      # The frames the passive WS rule reads — every non-control frame, with its own opcode.
      # `Probe.ws_messages_from` owns that projection (see the note there on the `opcode == 1`
      # filter that used to sit here and hid every BINARY frame from the rule).
      msgs = Probe.ws_messages_from(result.messages, flow_id: flow_id, repeater_id: repeater_id)
      @host.session.probe.scan_detail(detail, repeater_id: repeater_id, ws_messages: msgs)
    rescue
    end

    # The request side a Probe scan files the answer under, read off the view when the send
    # goes out (`RepeaterView#sent_request`). A WebSocket send is filed under its upgrade.
    private def sent_request_of(view : RepeaterView) : {String, String, Bool, Bool, String?, Bool}
      text = view.request_text
      if view.ws_mode? && !(upgrade = view.ws_upgrade_bytes).empty?
        text = String.new(upgrade).scrub
      end
      {view.target, text, view.http2?, view.auto_content_length?, view.sni_override, view.http3?}
    end

    # The persisted outbound frames a restored tab seeds, or nil when `text` is no replayable
    # handshake. A `[gori]` advisory row is gori talking ABOUT the socket; replaying one would
    # put its own sentence on the wire as a client frame (CLI::Run.ws_seed_rows).
    private def persisted_ws_messages(id : Int64, text : String) : Array(Store::WsOutMessage)?
      stored_ws_messages(id) if Repeater::WsEngine.replayable?(text)
    end

    private def stored_ws_messages(id : Int64) : Array(Store::WsOutMessage)
      CLI::Run.ws_seed_rows(@host.session.store.ws_messages_for_repeater(id))[0]
        .map { |m| Store::WsOutMessage.new(m.opcode, m.payload, m.shape) }
    end

    # Converge local repeater tabs with the project's `repeaters` rows after a peer
    # committed (or any writer-connection commit that bumps PRAGMA data_version —
    # including our own update_repeater_response after a successful send; the writer
    # holds a dedicated pool connection, so own commits ARE visible to the poll).
    # Keyed by db_id: update changed tabs in place (keeping the RepeaterView object so
    # an inflight result still matches by identity), append peer-created tabs, drop
    # peer-deleted ones — but NEVER touch a locked tab's request side (actively edited /
    # inflight / locally dirty). Its chip label (name, tags) still converges.
    def reconcile : Nil
      refresh_evidence_marker
      # Metadata only (no response BLOBs): converge the request side. A response is read only for
      # a tab that has none, or whose request a peer rewrote and sent (`adopt_peer_response`);
      # apply_peer_request never wipes one.
      rows = @host.session.store.repeaters_meta # ORDER BY position, id
      by_id = rows.index_by(&.id)
      cur_db = current_repeater_tab.try(&.db_id)
      cur_view = current_repeater_tab.try(&.view) # identity fallback for db_id-less (WS) tabs

      @repeaters.each do |tab|
        next unless (id = tab.db_id) && (row = by_id[id]?)
        v = tab.view
        # The chip label is not request side, so a lock (an edit, a send) never holds it: a
        # rename lands in the row before the next poll, and a CLI/MCP rename must show (#1807).
        v.name = row.name
        v.tags = Repeater::Tags.parse(row.tags)
        next if repeater_tab_locked?(tab)
        sync_peer_request(v, row, peer_frames: peer_frames?(tab, row.id))
        tab.row = row unless tab.row.try(&.request_side) == row.request_side
        adopt_peer_response(v, row) # after the request: the answer is for that one
      end

      local_ids = @repeaters.compact_map(&.db_id).to_set
      rows.each do |row|
        next if local_ids.includes?(row.id)
        # With its answer: an agent creates a session and sends it in one breath, and a tab
        # that said "not sent yet" invited the operator to send the request again.
        @repeaters << restored_tab(answered_row(row) || row)
      end

      @repeaters.reject! do |tab|
        (id = tab.db_id) && !by_id.has_key?(id) && !repeater_tab_locked?(tab)
      end

      @repeaters.sort_by! do |tab|
        if (id = tab.db_id) && (row = by_id[id]?)
          {row.position, id}
        else
          {Int32::MAX, Int64::MAX} # local-only / unsaved tabs sort last, stable
        end
      end

      @current_repeater_idx =
        if cur_db && (idx = @repeaters.index { |t| t.db_id == cur_db })
          idx
        elsif (cv = cur_view) && (idx = @repeaters.index(&.view.same?(cv)))
          idx # a db_id-less (WS) active tab: re-find by identity so the resort can't swap it
        elsif @repeaters.empty?
          -1
        else
          @current_repeater_idx.clamp(0, @repeaters.size - 1)
        end
    end

    # One stored row as a sub-tab: at project open, and for a session a peer created.
    private def restored_tab(r : Store::RepeaterRecord) : RepeaterTab
      view = new_view
      request_text = String.new(r.request)
      ws_msgs = persisted_ws_messages(r.id, request_text)
      # `r.captured?` is the only provenance that survives a restart: the view's own is not
      # persisted. Same carrier the Fuzzer and Miner tabs restore from. See
      # `RepeaterView#evidence?`.
      view.restore(r.target, request_text, r.http2?, r.auto_content_length?,
        r.response_head, r.response_body, r.response_error, r.response_duration_us, response_incomplete: r.response_incomplete,
        sni: r.sni || "", ws_messages: ws_msgs, ws_keep_key: r.ws_keep_key?,
        ws_http_only: r.ws_http_only?, tls_preset: r.tls_preset, evidence: r.captured?,
        http3: r.http3?)
      view.name = r.name                       # custom sub-tab label survives reopen
      view.tags = Repeater::Tags.parse(r.tags) # flat tags survive reopen (V31)
      seed_repeater_original(view, r.flow_id)
      # One count per tab here — the marker has to be right on the first frame of every tab
      # the operator can land on.
      view.frozen_count = @host.session.store.evidence_count_for(Store::LinkRefKind::Repeater, r.id)
      RepeaterTab.new(view, r.flow_id, r.id, r.without_answer)
    end

    # `row` with its stored answer, or nil when it was never sent. `repeaters_meta` says which
    # without reading the BLOB, so a poll over unsent tabs costs no extra query.
    private def answered_row(row : Store::RepeaterRecord) : Store::RepeaterRecord?
      return nil if row.response_body_size.nil? && row.response_error.nil?
      @host.session.store.get_repeater_full(row.id)
    end

    private def holds_row?(view : RepeaterView, row : Store::RepeaterRecord) : Bool
      view.request_side_matches?(row.target, row.request, row.http2?,
        row.auto_content_length?, row.sni, row.ws_keep_key?, row.ws_http_only?,
        row.tls_preset, http3: row.http3?)
    end

    # Did a peer replace the WebSocket frames of a tab nobody is editing here? They are rows of
    # their own, so the request row says nothing about them. The frames are read only when their
    # stamp moved, which keeps the ordinary poll at one indexed row per WebSocket tab.
    private def peer_frames?(tab : RepeaterTab, id : Int64) : Bool
      return false unless tab.view.ws_content?
      stamp = @host.session.store.repeater_frames_stamp(id)
      had = tab.frames_stamp
      return false if stamp == had
      tab.frames_stamp = stamp
      # No rows where there were some: a peer cleared the list, unless this tab did.
      stamp ? peer_ws_messages?(tab.view, id) : !tab.view.ws_out_messages_raw.empty?
    end

    # The request side a peer committed, into a tab nobody is editing here.
    private def sync_peer_request(view : RepeaterView, row : Store::RepeaterRecord, peer_frames : Bool) : Nil
      # Only re-apply when the PERSISTED request side actually changed (data_version
      # also bumps on capture/response writes, so most polls touch an identical row).
      return if !peer_frames && holds_row?(view, row)
      # Soft sync: request/target/flags only. Full restore() would reset the
      # focus and clear @result (no response BLOBs on this path) — that is the
      # "send then response vanishes / focus jumps" bug.
      row_request_text = String.new(row.request)
      ws_msgs = persisted_ws_messages(row.id, row_request_text)
      view.apply_peer_request(row.target, row_request_text, row.http2?, row.auto_content_length?,
        sni: row.sni || "", ws_messages: ws_msgs, ws_keep_key: row.ws_keep_key?,
        ws_http_only: row.ws_http_only?, tls_preset: row.tls_preset, evidence: row.captured?,
        reseeds: !row.flow_id.nil?, http3: row.http3?)
      seed_repeater_original(view, row.flow_id) # baseline may need re-seed if it was empty
    end

    # The answer a peer stored on this row, while the row still holds the request it answers:
    # into a tab that never held one, and into a tab whose request a peer rewrote, where the
    # answer on screen is for a request the tab no longer shows. A resend of the same request
    # leaves the operator's answer where it is. A WebSocket tab is left alone: its answer is a
    # transcript, not this pair.
    private def adopt_peer_response(view : RepeaterView, row : Store::RepeaterRecord) : Nil
      stored = {row.response_request_sha256, row.response_duration_us, row.response_body_size, row.response_incomplete}
      stored_anew = view.stored_answer != stored
      view.stored_answer = stored
      return if view.ws_mode? || Evidence.drifted?(row)
      # The digest covers the request, not the target, so an unchanged answer beside a new
      # target is the old one.
      return if view.answered? && !(view.follows_peer? && stored_anew && row.response_request_sha256.presence)
      return unless full = answered_row(row)
      view.adopt_response(full.response_head, full.response_body, full.response_error, full.response_duration_us, full.response_incomplete)
    end

    # Which handshake a WS tab holds, for the status line that announces the seed. The two
    # transports need different things of the operator — an h1 upgrade has a
    # `Sec-WebSocket-Key` (`␣Pw`) and an h2 one has none — so a line that named neither left
    # `^V`'s two-vs-three stops unexplained.
    private def transport_word(view : RepeaterView) : String
      view.http2? ? "RFC 8441 extended CONNECT over h2" : "RFC 6455 upgrade over h1"
    end

    # --- lifecycle / verbs ---
    # Open flow `id` as a new Repeater tab. Shared by History's ^R and the Issues tab's
    # "send evidence to Repeater". No-op if the flow is gone (pruned).
    def repeater_flow(id : Int64) : Nil
      return unless detail = @host.session.store.get_flow(id)
      view = new_view
      # A seed asks a NARROWER question than a display surface does (#742). History's MESSAGES
      # pane shows a transcript because one was captured; this has to hand the operator a tab
      # whose `^R` actually re-opens the socket. So the gate is "does this capture carry a
      # handshake gori can re-send", which is `WsEngine.replayable?` — the Repeater's own
      # predicate, the one `Repeater::Plan` also derives WS-ness from. The `row.status == 101`
      # that used to stand here was the h1 handshake's status wearing that question's clothes.
      #
      # BOTH handshakes now answer yes: an RFC 6455 `Upgrade:` head and an RFC 8441 extended
      # CONNECT (#733). The second used to land on the plain-HTTP branch below with a status
      # line explaining that its frames were not seeded, because there was no h2 WebSocket send
      # path; `WsEngine` reads the transport off the handshake bytes now, so the branch that
      # said so is gone and the seed is the same seed.
      if Repeater::WsEngine.replayable?(String.new(detail.request_head))
        # WebSocket: seed the editor with the recorded client→server messages. The tab is
        # session-only (db_id nil) — WS transcripts aren't persisted/synced.
        # A `[gori]` advisory is a diagnostic gori wrote ABOUT the socket, never a frame the
        # client sent — the drop is named on the status line below, not made in silence.
        all_out, notice_dropped = CLI::Run.ws_seed_rows(@host.session.store.ws_messages(id))
        view.load_ws(detail, all_out.map { |m| Store::WsOutMessage.new(m.opcode, m.payload, CLI::Run.seed_shape(m.shape)) })
        @repeaters << RepeaterTab.new(view, id, nil)
        # The pane is text-only (one message per line), so a frame it cannot represent is not
        # shown and not editable — but it is still in the seed and still replays, as long as
        # the list is left alone. Say which, rather than letting the operator guess.
        #
        # "cannot represent" is now more than binary: a PING, a PONG, a CLOSE with a code, an
        # RSV1 frame and a FIN=0 fragment are all capturable since V7, and a line of text
        # cannot say which of those it is.
        unshown = view.ws_unshown_seed
        note = unshown.empty? ? "" : " — #{Gori.plural(unshown.size, "frame")} not shown (#{unshown.join(", ")}); #{unshown.size == 1 ? "it replays" : "they replay"} unless you edit the list"
        note += " · #{CLI::Run.ws_notice_dropped_note(notice_dropped)}" if notice_dropped > 0
        @host.status("ws repeater: #{view.summary} (#{transport_word(view)}) — #{edit_keys} edit messages " \
                     "(one per line)#{note} · #{send_key} send · esc back")
      elsif grpc_flow?(detail)
        # gRPC: head editable as text; a unary call's message payload is hex-editable (^X)
        # and reframed on send. Session-only (db_id nil) — the binary body can't round-trip
        # the text-keyed repeaters store.
        view.load_grpc(detail)
        @repeaters << RepeaterTab.new(view, id, nil)
        tip = view.grpc_reframable? ? "#{edit_keys} edit head · #{shortcut_label("repeater.toggle-hex")} payload" : "#{edit_keys} edit head/metadata"
        @host.status("grpc repeater: #{view.summary} — #{tip} · #{send_key} send · esc back")
      elsif saml_doc = saml_request_doc(detail)
        # SAML: split — full request envelope + the decoded XML payload (re-encoded into
        # the param on send). Session-only (db_id nil): the binding/param reconstruction
        # context isn't persistable through the text repeaters store.
        view.load_saml(detail, saml_doc)
        @repeaters << RepeaterTab.new(view, id, nil)
        @host.status("saml repeater: #{view.summary} — envelope + decoded XML · #{shortcut_label("repeater.toggle-decoded")} switch · #{send_key} send · esc back")
      elsif gql = graphql_op(detail)
        # GraphQL: split — full request envelope + the query/variables payload (re-encoded
        # into the JSON body on send). Session-only (db_id nil) like the others.
        view.load_graphql(detail, gql)
        @repeaters << RepeaterTab.new(view, id, nil)
        @host.status("graphql repeater: #{view.summary} — envelope + query/vars · #{shortcut_label("repeater.toggle-decoded")} switch · #{send_key} send · esc back")
      else
        view.load(detail)
        @repeaters << new_tab(view, id, persist_new_repeater(view, id))
        # `⇧1-9`, not `^1-9`: Ctrl+digit carries no control character, so on many terminals the
        # jump never arrives at all — which is why docs/content/guide/hotkeys.md calls ⇧1-9 the
        # primary and the SUBTABS strip one keypress away says `⇧1-9 jump`. An arrival hint is
        # the first thing read on this tab; it must not teach the alias that might not land.
        @host.status("repeater: #{view.summary} — #{graphql_raw_note(detail)}#{edit_keys} edit · #{send_key} send · #{shortcut_label("repeater.new")} new · ⇧1-9 switch · esc back")
      end
      @current_repeater_idx = @repeaters.size - 1
      reveal_active_subtab
      @host.goto_tab(:repeater)
    end

    # Open a fresh, hand-authored repeater session (Repeater `^N`) — a blank request.
    def repeater_new : Nil
      view = new_view
      view.load_blank
      @repeaters << new_tab(view, nil, persist_new_repeater(view, nil))
      @current_repeater_idx = @repeaters.size - 1
      reveal_active_subtab
      @host.goto_tab(:repeater)
      @host.status("new repeater — #{edit_keys} edit the request & target · #{send_key} send · ⇧1-9 switch · esc back")
    end

    # Open a hand-authored repeater session from an arbitrary request (Miner finding, etc.).
    # No source flow_id — the request is the seed; same persistence path as ^N.
    # `name` is an optional sub-tab chip label (e.g. the Miner param that was injected).
    #
    # `captured` is the text whose `§` and `$NAME`s the operator did not write
    # (`RepeaterView#load_captured`). `flow_id` is the flow they came from. Given alone it says
    # every byte of the request is that capture's, re-sent (an Authorize identity's).
    def repeater_from_request(target : String, request_text : String, http2 : Bool, sni : String?,
                              name : String? = nil, tls_preset : String? = nil, http3 : Bool = false,
                              captured : String? = nil, flow_id : Int64? = nil, auto_cl : Bool = true) : Nil
      view = new_view
      captured ||= request_text if flow_id
      if captured
        view.load_captured(target, request_text, captured, http2, auto_cl, sni: sni || "", tls_preset: tls_preset, http3: http3)
        seed_captured_original(view, flow_id, whole: captured == request_text)
      else
        view.restore(target, request_text, http2, auto_cl, sni: sni || "", tls_preset: tls_preset, http3: http3)
      end
      if n = name.try(&.strip).presence
        view.name = n
      end
      db_id = persist_new_repeater(view, flow_id)
      if (id = db_id) && (chip = view.name)
        unless @host.session.store.set_repeater_name(id, chip)
          @host.status("repeater opened, but its “#{chip}” label was NOT saved (project busy)")
        end
      end
      @repeaters << new_tab(view, flow_id, db_id)
      @current_repeater_idx = @repeaters.size - 1
      reveal_active_subtab
      @host.goto_tab(:repeater)
    end

    # The diff baseline of a tab `load_captured` seeded: the capture's answer. `whole` is a
    # request with no byte of the operator's in it, where the capture is not asked which `§` and
    # `$NAME` are theirs (`seed_repeater_original`).
    private def seed_captured_original(view : RepeaterView, flow_id : Int64?, whole : Bool) : Nil
      return seed_repeater_original(view, flow_id) unless whole
      return unless flow_id && (detail = @host.session.store.get_flow(flow_id))
      view.seed_original(detail.response_head, detail.response_body)
    end

    # What `repeater_from_request` is told of a tool's result. `source` is the captured text the
    # tool's session came from, nil when the operator wrote it, and `injected` what the tool put
    # in: a payload or a parameter name, often read off the target's own traffic. Both went out
    # as data. nil when there is nothing in the request a draft would read as anything else.
    def self.captured_seed(request : String, source : String?, injected : String) : String?
      return "#{source}\n#{injected}" if source
      injected if Fuzz::Template.marker_bytes_in?(request.to_slice) || Env.may_contain_tokens?(injected)
    end

    # Open a request still HELD at Intercept as a new tab, without deciding the hold. See
    # `RepeaterView#load_held` for the provenance; session-only (db_id nil) like a gRPC or split
    # tab, because the one column a reopened row reads provenance from is `flow_id`, and a held
    # request has none yet.
    def repeater_held(target : String, request : String, held : String, http2 : Bool,
                      auto_cl : Bool, held_id : Int64? = nil, http3 : Bool = false) : Nil
      view = new_view
      view.load_held(target, request, held, http2, auto_cl, held_id, http3: http3)
      @repeaters << RepeaterTab.new(view, nil, nil)
      @current_repeater_idx = @repeaters.size - 1
      reveal_active_subtab
      @host.goto_tab(:repeater)
    end

    # Open the front tab's request as an exact HTTP/2 / HTTP/3 field list in a sub-tab of its own
    # (`RepeaterView#field_list_mode?`). The source tab keeps its text: the list can hold shapes
    # that text cannot, so there is no way back into it. Session-only (db_id nil).
    def repeater_open_field_list : Nil
      return unless (src = current_view) && src.loaded?
      src.commit_chain_pane
      src.flush_decoded_edits if src.decode_mode?
      seed = src.field_list_seed
      return @host.status("field list: #{Hotkeys.expand_menu_paths(@host.session.registry, seed)}") if seed.is_a?(String)
      view = new_view
      begin
        view.load_field_list(seed, src)
      rescue ex : Repeater::FieldList::Error
        return @host.status("field list: #{ex.message}")
      end
      @repeaters << RepeaterTab.new(view, nil, nil)
      @current_repeater_idx = @repeaters.size - 1
      reveal_active_subtab
      @host.goto_tab(:repeater)
      # The footer names the keys; the status row is short, so what is lost on quit comes early.
      @host.status("field list: #{Gori.plural(seed.fields.size, "field")} over #{view.http_label}, sent as written · " \
                   "not saved with the project · no $ tokens or session slot")
    end

    # The Intercept holds an open tab was seeded from (`repeater_held`): the reaper counts each
    # as watched for as long as its tab is open.
    def held_source_ids : Set(Int64)
      @repeaters.compact_map(&.view.held_id).to_set
    end

    # Content-only clone of the active sub-tab (Space → Duplicate). No flow_id / links.
    # gRPC and split-decode tabs stay session-only (db_id nil), matching open-from-History.
    # Duplicates the MARKED sub-tabs when the strip carries marks, the active one otherwise
    # (`target_subtab_indices` — the one target rule). Capped, but NOT confirm-gated: the
    # confirms in this tab guard what is destructive (close) or outbound (send), and a
    # duplicate only opens tabs the operator can close again with the key they just used.
    def repeater_duplicate : Nil
      srcs = target_views
      return @host.status("no repeater open to duplicate") if srcs.empty?
      if srcs.size > Runner::BATCH_SUBTAB_CAP
        @host.status("#{srcs.size} sub-tabs marked — duplicate is capped at #{Runner::BATCH_SUBTAB_CAP}")
        return
      end
      if hidden_marked_count > 0
        @host.confirm("DUPLICATE SUB-TABS", marked_subtab_question("Duplicate", batch_subtab_refs || [] of SubtabRef),
          confirm_label: "duplicate", danger: false) do
          live = srcs.select { |v| @repeaters.any?(&.view.same?(v)) }
          next if live.empty?
          live.size > 1 ? duplicate_views(live) : duplicate_one(live.first)
        end
        return
      end
      srcs.size > 1 ? duplicate_views(srcs) : duplicate_one(srcs.first)
    end

    private def duplicate_views(srcs : Array(RepeaterView)) : Nil
      lost = srcs.count { |v| duplicate_view(v) }
      msg = "duplicated #{Gori.plural(srcs.size, "sub-tab")} (#{@repeaters.size} open)"
      msg += " — #{lost} without their ws frames (project busy); those tabs stay dirty so a later save retries" if lost > 0
      @host.status(msg)
    end

    private def duplicate_one(src : RepeaterView) : Nil
      if duplicate_view(src)
        @host.status("duplicated repeater (#{@repeaters.size} open) — ws frames NOT saved (project busy), the tab stays dirty so a later save retries")
      else
        @host.status("duplicated repeater (#{@repeaters.size} open)")
      end
    end

    # Clone one session into a new sub-tab. Toast-free (the callers own the sentence);
    # returns whether the clone's WebSocket frames failed to persist.
    private def duplicate_view(src : RepeaterView) : Bool
      src.flush_decoded_edits if src.decode_mode?
      view = new_view
      view.duplicate_from(src)
      db_id = view.session_only? ? nil : persist_new_repeater(view, nil)
      persist_clone_extras(db_id, view, stored_digest(src)) if db_id
      frames_lost = !persist_clone_frames(db_id, view)
      @repeaters << new_tab(view, nil, db_id, owes_row: !view.session_only?)
      @current_repeater_idx = @repeaters.size - 1
      reveal_active_subtab
      frames_lost
    end

    # The clone's WebSocket frames, which come along even on an HTTP-mode duplicate. False when
    # its new ROW committed and only they rolled back. Skipping `ws_out_persisted` is what leaves
    # something to retry from: `duplicate_from` already marks the view dirty, so the next
    # `save_current_repeater` writes the frames again — declaring them persisted here would have
    # finished a duplicate that holds none.
    private def persist_clone_frames(db_id : Int64?, view : RepeaterView) : Bool
      return true unless db_id && view.ws_content?
      return false unless @host.session.store.update_repeater_ws_messages(db_id, view.ws_out_messages_raw)
      view.ws_out_persisted
      true
    end

    # What the row behind `src` says its stored response answered.
    private def stored_digest(src : RepeaterView) : String?
      return unless id = @repeaters.find(&.view.same?(src)).try(&.db_id)
      shown_answer_digest(src, id)
    end

    # Hold the tab ^W is about to close for Reopen closed tab, and answer what records it once
    # the close went through (a refused DELETE leaves the saved tab, which comes back by itself).
    private def closed_repeater_keeper(tab : RepeaterTab, idx : Int32) : Proc(Nil)
      src = tab.view
      digest = src.sent_result ? stored_digest(src) : nil
      src.flush_decoded_edits if src.decode_mode?
      saved = !tab.db_id.nil? || tab.owes_row?
      copy = new_view
      copy.reopen_from(src)
      -> {
        closed_subtabs.remember(copy.label(Chrome::SUBTAB_LABEL_MAX), copy.held_bytes) do
          reopen_repeater(copy, tab.flow_id, saved, digest, idx)
        end
      }
    end

    # Put a closed tab back where it was, as a new session: the row it had is gone. `saved` is
    # whether it had one, since a gRPC or decoded tab lives in this window only.
    private def reopen_repeater(view : RepeaterView, flow_id : Int64?, saved : Bool, digest : String?, idx : Int32) : Nil
      save_current_repeater
      store = @host.session.store
      flow_id = nil unless flow_id && store.get_flow(flow_id)
      db_id = saved ? persist_new_repeater(view, flow_id) : nil
      if db_id
        persist_clone_extras(db_id, view, digest)
        store.set_repeater_tags(db_id, Repeater::Tags.serialize(view.tags)) unless view.tags.empty?
      end
      frames_saved = persist_clone_frames(db_id, view)
      seed_repeater_original(view, flow_id)
      at = idx.clamp(0, @repeaters.size)
      @repeaters.insert(at, new_tab(view, flow_id, db_id, owes_row: saved))
      store.set_repeater_positions(@repeaters.compact_map(&.db_id)) if db_id
      @current_repeater_idx = at
      reveal_active_subtab
      @host.focus_body
      lost = saved && (db_id.nil? || !frames_saved)
      @host.status("reopened “#{view.label(28)}” as a new tab#{" — NOT saved yet (project busy)" if lost}")
    end

    # What `insert_repeater` does not take: the clone's "<name> copy" chip and the response it
    # shows. Without them the row read `Untitled`/`unsent` to `repeater list` and MCP, and a
    # restart showed neither. The response stays paired with the request its SOURCE sent
    # (that row's digest), so an edited clone reports drift as its source would.
    private def persist_clone_extras(id : Int64, view : RepeaterView, digest : String?) : Nil
      store = @host.session.store
      view.name.try { |n| store.set_repeater_name(id, n) }
      # This is a new row. A partial response or failure is the only
      # answer the copy has, even when the source kept an older success.
      return unless res = view.sent_result
      store.update_repeater_response(id, res.head, res.body, res.error, res.duration_us, request_sha256: digest, incomplete: res.incomplete?)
    end

    # A tab over the row `persist_new_repeater` just wrote. nil = not saved, which the next save
    # makes good when `owes_row`.
    private def new_tab(view : RepeaterView, flow_id : Int64?, db_id : Int64?, owes_row : Bool = true) : RepeaterTab
      RepeaterTab.new(view, flow_id, db_id, db_id.try { |id| @host.session.store.get_repeater(id) },
        owes_row: owes_row && db_id.nil?)
    end

    # Insert a freshly-opened repeater tab into the store so it has a stable row id (the
    # reconcile key). A closing store returns 0 → nil, leaving the tab unsaved.
    private def persist_new_repeater(view : RepeaterView, flow_id : Int64?) : Int64?
      # The NEXT position in the saved order, not `@repeaters.size`: the two agree only while
      # the position space is dense, and every close leaves a hole. A workbench at {0,1,2,5,6}
      # handed a new tab position 5, and `reconcile`'s `{position, id}` sort then dropped it
      # into the MIDDLE of the strip — which a batch duplicate (#683) made visible three tabs
      # at a time. MCP and the CLI already ask the store (#904); this was the last caller
      # passing the count.
      frames = view.ws_content? ? view.ws_out_messages_raw.map(&.payload) : [] of Bytes
      id = @host.session.store.insert_repeater(view.target, view.request_text.to_slice, view.http2?,
        view.auto_content_length?, flow_id || Store.captured_ref(view.captured_seed, view.request_text, frames),
        @host.session.store.next_repeater_position, view.sni_override,
        ws_keep_key: view.ws_keep_key?, ws_http_only: view.ws_http_only?,
        # …and the fingerprint (#844). `duplicate_from` deliberately copies it ("a send knob,
        # so the clone sends the handshake its source would"), and leaving it out of the INSERT
        # meant the row said "no override" until some later save-on-leave committed: a peer
        # session reconciling the project, `repeater list` and MCP all read nil off the row
        # while the chip on screen read ` TLS chrome `, and a crash before that save lost it.
        tls_preset: view.tls_preset, http3: view.http3?)
      id == 0 ? nil : id
    end

    # Confirm before closing a repeater sub-tab (^W) — the edited request + last response
    # are discarded. No-op when no repeater is open.
    #
    # Reads `target_subtab_indices`, so ^W closes the MARKED sub-tabs when the strip carries
    # marks and the active one otherwise — the one target rule, not a second gesture. The
    # indices are resolved to views before the confirm opens: the dialog's action runs from
    # `on_close`, after the overlay is restored, and a reconcile landing in that gap would
    # make an index name a different session.
    def request_close : Nil
      return unless tab = current_repeater_tab
      if refs = batch_subtab_refs
        @host.confirm("CLOSE REPEATERS", "#{marked_subtab_question("Close", refs)}\n#{keys("{space:repeater.reopen}")} brings back the last #{ClosedSubtabs::LIMIT} in this window, without their links.",
          confirm_label: "close", danger: true) { close_marked_repeaters(refs) }
        return
      end
      # Capture the VIEW, not the index: the confirm's action runs from `on_close` a reconcile
      # poll later, and a peer that deleted or reordered this session in that gap would leave
      # `@current_repeater_idx` naming a DIFFERENT tab — the batch arm resolves to views before
      # the dialog for exactly this reason, and the single arm has to as well.
      v = tab.view
      @host.confirm("CLOSE REPEATER", "Close repeater “#{tab.view.label(28)}”?\n#{keys("{space:repeater.reopen}")} brings it back in this window, without its links.",
        confirm_label: "close", danger: true) { close_repeater_view(v) }
    end

    # Close the sub-tab holding `view` by IDENTITY, or say it is already gone. The index the
    # single ^W confirm captured can name another session by the time the dialog resolves
    # (a peer delete/reorder in the gap), so an index is unsafe from a deferred action —
    # this re-finds the tab from the view every time.
    private def close_repeater_view(view : RepeaterView) : Nil
      idx = @repeaters.index(&.view.same?(view))
      return @host.status("repeater already closed") unless idx
      orphaned = close_repeater_at(idx)
      @host.status(TabClose.message(@repeaters.empty? ? keys("closed repeater — none open ({repeater.new} new · {history.repeater} from History)") : "closed repeater (#{@repeaters.size} open)", orphaned))
    end

    # The batch arm of ^W: the shared driver loops the same per-tab teardown high index →
    # low, hands the marks back and says one sentence, then re-resolves focus (the strip may
    # be gone entirely once five chips close at once).
    private def close_marked_repeaters(refs : Array(SubtabRef)) : Nil
      @host.status(close_marked_subtabs(refs))
      @host.resolve_subtab_focus
    end

    # The mark set's teardown hook: close sub-tab `idx` saying nothing, so a batch can loop
    # it and own the one sentence at the end.
    protected def close_subtab_at(idx : Int32) : Bool
      close_repeater_at(idx)
    end

    # Close sub-tab `idx` and report whether the store rolled its DELETE back. Toast-free —
    # both the single ^W and the batch build their own sentence from it.
    private def close_repeater_at(idx : Int32) : Bool
      return false if idx < 0 || idx >= @repeaters.size
      closing = @repeaters[idx].view
      keep = closed_repeater_keeper(@repeaters[idx], idx)
      # Finish a running minimize job NOW: once the view leaves @repeaters the drain drops
      # its remaining events (incl. the terminal Report), so jobs.finish would never run and
      # the bottom-bar spinner would animate forever.
      #
      # STOP the run as well as the job. Finishing the job alone only took the spinner off the
      # bar: the fiber kept probing the origin up to Minimize::SEND_CAP times against a tab the
      # operator had just closed, which is a live pentest tool talking to a target its operator
      # believes it is disconnected from. `stop` is observed before the run's next send.
      if (mj = @minimize_job) && mj[0].same?(closing)
        @minimize_stop.try(&.stop)
        @host.jobs.finish(mj[1], :stopped, "closed")
        @minimize_job = nil
        @minimize_stop = nil
      end
      # A timing run against the tab being closed — either half of its pair — stops and is
      # detached so neither a buffered progress tick nor a terminal report fires for a closed tab.
      if @timing_stop && @timing_members.any?(&.same?(closing))
        @timing_stop.try(&.stop)
        @timing_stop = nil
        @timing_view = nil
        @timing_members.clear
      end
      # …and so does an open event stream (#1631), which would otherwise read on unbounded.
      closing.live.try(&.stop) if closing.inflight?
      close_live_ws(closing) # …and a live WebSocket session (#1630), off the UI fiber
      # `delete_repeater` has always reported whether the DELETE committed (it is `exec_task_ok`)
      # and this was the last caller ignoring it; MCP's `delete_repeater` already surfaces it.
      orphaned = (id = @repeaters[idx].db_id) ? !@host.session.store.delete_repeater(id) : false # also propagates the close to peer sessions
      @repeaters.delete_at(idx)
      keep.call unless orphaned
      # The active chip follows the removal rather than being clamped blindly: closing a tab
      # to the LEFT of it slides it down one, which a bare clamp would read as "stay put" and
      # land the operator on the neighbour of the session they were editing.
      @current_repeater_idx -= 1 if idx < @current_repeater_idx
      @current_repeater_idx = @repeaters.empty? ? -1 : @current_repeater_idx.clamp(0, @repeaters.size - 1)
      orphaned
    end

    # Stop the one running minimize on a project-level exit (leave project / quit), for the
    # same reasons close_repeater_at does it per tab. Two distinct halves:
    #
    #   * finish the JOB, because the Runner is about to unwind: `drain_results` never runs
    #     again to see the terminal Report, so the job would stay :running forever in a Jobs
    #     registry the next open no longer shares.
    #   * stop the RUN, because a bounded probe run is not a stopped one. This used to read
    #     "Minimize has no `request_stop` seam … so finishing the job is the whole treatment
    #     here" — and that was the bug: the operator left the project, the spinner and the run
    #     row vanished, the leave-confirm reported the job stopped, and the fiber kept sending
    #     to the origin up to Minimize::SEND_CAP times. It has a seam now
    #     (Repeater::Minimize::Stop), on the shape of DiscoverRun#request_stop.
    #
    # A timing run is a bounded probe run as well — up to MAX_ITERATIONS pairs — so it is stopped
    # here too; it has no job row to finish. An open event stream (#1631) is not bounded at all.
    def stop_all : Nil
      @timing_stop.try(&.stop)
      @repeaters.each { |t| t.view.live.try(&.stop) if t.view.inflight? }
      # Close every live WebSocket session on a project-level exit (#1630). `close` blocks, so
      # spawn each — the Runner is unwinding and must not stall on a CLOSE grace.
      @repeaters.each { |t| close_live_ws(t.view) }
      # Abort every in-flight connect: a still-dialing one returns a refusal, and one that
      # completes after this closes its own socket (it reads the flag). Then drain any opened
      # session already sitting in the channel the leaving drain will not consume.
      @ws_connect_flags.each { |f| f[0] = true }
      while pair = poll(@ws_open_results)
        pair[1].session.try { |s| spawn(name: "gori-ws-close") { s.close rescue nil } }
      end
      return unless mj = @minimize_job
      @minimize_stop.try(&.stop)
      @host.jobs.finish(mj[1], :stopped, "project closed")
      @minimize_job = nil
      @minimize_stop = nil
    end

    # Apply a REFUSED send's result to its view here and now, on the UI fiber, instead of
    # handing it to @repeater_results / @ws_results.
    #
    # Those channels exist to carry a result from a BACKGROUND send fiber to the fiber that owns
    # view state. A refusal never left the UI fiber — and that fiber is also the channels' only
    # CONSUMER: `drain_results` runs only AFTER `drain_burst`, which handles up to
    # `Runner::CHAR_DRAIN_CAP` (65_536) coalesceable events before returning, and Enter IS
    # coalesceable (it carries `char: '\r'`). A bare `send` into an 8-slot buffer therefore
    # parks the ONLY consumer inside `Channel#send` the moment a ninth refusal lands in one
    # input burst: no input, no render, no drain, terminal left in raw/alt mode — while the
    # proxy keeps capturing on other fibers, so the process still looks alive. A repeater tab
    # whose target is refused (Sandbox on, or an EXCLUDE rule) plus a ten-line paste is enough;
    # `PasteNewline` drops only the LF of each CR-LF pair, so ten lines deliver ten Enters.
    #
    # `select/when…/else` — what the three BACKGROUND sends beside these use — would unblock it
    # by DROPPING, and that is the wrong trade for this message: a late result is redundant,
    # whereas the refusal is the operator's only proof the send did not happen, and dropping it
    # leaves the pane showing the previous response as if nothing had been attempted. Applying
    # inline can neither block nor drop, and it lands a tick sooner. Safe because this is
    # verbatim what the drain would have done on the same fiber (`view.apply` and friends are
    # pure view state; the drain's store write + probe scan are gated on `result.ok?`, and a
    # refusal never is).
    #
    # The flag is the one thing the hand-off still owed the shell: a true `drain_results` is
    # what makes the Runner re-run `search_recompute` over the changed response pane and mark
    # the frame dirty.
    private def apply_refusal(& : -> Nil) : Nil
      yield
      @refusal_applied = true
    end

    # The store a send should be recorded into, or nil when the operator has recording off.
    # Read on the UI fiber and handed to the send fiber as a captured local, so a toggle mid-
    # flight cannot change what an in-progress send does.
    private def history_record_store : Store?
      Settings.repeater_record_history? ? @host.session.store : nil
    end

    # Write one repeater send to History and return the note the run loop puts on the status
    # line — the flow id, or why the row did not land.
    #
    # A class method, and off the controller on purpose: it runs on the SEND FIBER, which must
    # never read a controller ivar (the same rule the minimize and ws fibers follow). The send
    # ALREADY happened by the time this is called, so a refused write is a note beside the
    # response and never a failed send — the contract `gori run repeater send --record-history`
    # keeps when it warns on STDERR and returns no id.
    def self.record_send(store : Store, plan : Repeater::Plan, result : Repeater::Result,
                         sent_at : Int64, wire : Bytes, source_ref : String?) : String
      fid = Repeater::HistoryRecord.record(store, plan, result, sent_at, wire,
        surface: Gori::FlowSource::Surface::Tui, source_ref: source_ref)
      # A row holds an HTTP/1.1 head, so a field list is filed as its projection.
      plan.h2_fields ? "History ##{fid} (as HTTP/1.1 text)" : "History ##{fid}"
    rescue ex : Gori::Error
      ::Log.warn(exception: ex) { "repeater History record failed" }
      "not recorded (#{ex.message})"
    end

    # " as admin" for the send line, or "" while nothing is active.
    #
    # The ACTIVE SESSION SLOT is named where the send is initiated, not only on the `session:`
    # chip. A slot's header overlay is applied at `Repeater::Sender` — AFTER the editor's
    # bytes — so the pane shows one request and the wire carries another, and this is the one
    # line that reconciles them. Silent for as-captured, which is the default.
    private def sending_as : String
      (name = Gori::Env.active_slot_name) ? " as #{name}" : ""
    end

    # "· not recorded (…)" for the one send shape that History recording does not cover, said
    # ONCE per process. The setting is on by default, so silence on these paths would read as
    # "it was recorded"; saying it on every send would be noise on a pane an operator hammers.
    private def unrecorded_note(what : String) : String
      return "" unless Settings.repeater_record_history?
      return "" if @unrecorded_notice
      @unrecorded_notice = true
      " · not recorded (#{what})"
    end

    # ^R sends the MARKED sub-tabs when the strip carries marks, the active one otherwise
    # (`target_subtab_indices` — the one target rule). Two or more ask HOW on one card, which is
    # also the only stop before N live requests leave from one keypress.
    def repeater_send : Nil
      unless refs = batch_subtab_refs
        current_repeater_tab.try { |tab| send_or_split(tab) }
        return
      end
      # Resolved to TABS before a card: its action runs after the card closed, and a reconcile
      # in that gap would make an index name another session (the same reason the rename prompt
      # captures its view).
      tabs = refs.compact_map { |r| @repeaters.find(&.view.same?(r)) }
      case tabs.size
      when 0 then nil
      when 1 then send_marked_one(tabs.first)
      else        ask_send_mode(tabs)
      end
    end

    # One marked sub-tab. The chip marked last is not always the tab on screen, so a request the
    # operator is not looking at is named before it goes.
    private def send_marked_one(tab : RepeaterTab) : Nil
      return send_or_split(tab) if current_repeater_tab.try(&.view.same?(tab.view))
      @host.confirm("SEND THE MARKED SUB-TAB", "Send #{subtab_ref_label(tab.view)}?\nIt is marked; the sub-tab on screen is not.",
        confirm_label: "send", danger: false) { still_open?(tab) && send_or_split(tab) }
    end

    # Is the tab a dialog was about still here? A peer can delete its session while the operator
    # reads the question, and the answer must not send a request no tab holds.
    private def still_open?(tab : RepeaterTab) : Bool
      return true if @repeaters.any?(&.view.same?(tab.view))
      @host.status("the sub-tab was closed meanwhile — nothing was sent")
      false
    end

    # A tab saved with several requests in it (the old `%%%` syntax) offers to open each in a
    # sub-tab of its own. "send as is" is the byte-exact send of the whole pane as one request.
    private def send_or_split(tab : RepeaterTab) : Nil
      unless requests = tab.view.legacy_group
        send_repeater_tab(tab)
        return
      end
      @host.confirm_or_alt("SPLIT INTO SUB-TABS",
        "This tab holds #{requests.size} requests separated by %%%.\nOpen each in its own sub-tab, marked to send?",
        confirm_label: "split", alt_label: "send as is", danger: false) do |as_is|
        if still_open?(tab)
          as_is ? send_repeater_tab(tab) : split_legacy_group(tab, requests)
        end
      end
    end

    # The original tab stays as it is: nothing the operator saved is dropped by looking at it.
    private def split_legacy_group(tab : RepeaterTab, requests : Array(String)) : Nil
      first = @repeaters.size
      views = requests.map_with_index do |text, i|
        view = new_view
        view.restore_split(tab.view, text, i + 1)
        db_id = persist_new_repeater(view, nil)
        if (id = db_id) && (name = view.name)
          @host.session.store.set_repeater_name(id, name)
        end
        @repeaters << new_tab(view, nil, db_id)
        view.as(SubtabRef)
      end
      @current_repeater_idx = first
      @subtab_marks.clear
      @subtab_marks.mark_all(views)
      reveal_active_subtab
      @host.status("opened #{views.size} sub-tabs, all marked — #{send_key} sends them")
    end

    # "#2 cart": the sub-tab as the strip numbers it.
    private def subtab_ref_label(view : RepeaterView) : String
      "#{subtab_number(view)} #{view.label}"
    end

    private def subtab_number(view : RepeaterView) : String
      "##{(@repeaters.index(&.view.same?(view)) || 0) + 1}"
    end

    # The send card over two or more marked sub-tabs.
    private def ask_send_mode(tabs : Array(RepeaterTab)) : Nil
      # Capped like every other batch that fans out per marked item. Close is uncapped —
      # closing thirty tabs is housekeeping — but this one dials thirty origins at once.
      if tabs.size > Runner::BATCH_SUBTAB_CAP
        @host.status("#{tabs.size} sub-tabs marked — a batch send is capped at #{Runner::BATCH_SUBTAB_CAP}")
        return
      end
      if old = tabs.find(&.view.legacy_group)
        @host.status("#{subtab_number(old.view)} holds several requests (%%%) — unmark it, then #{send_key} on it splits it")
        return
      end
      revision = @subtab_marks.revision
      last = @last_marked_send
      card = RepeaterSendCard.new(tabs.size, tabs.map(&.view.target.strip).uniq!.join(", "), send_card_rows(tabs),
        selected: last && last[0] == revision ? last[1] : RepeaterSendCard::Mode::Separately,
        hidden: hidden_marked_count)
      @host.open_repeater_send(card) do |mode|
        @last_marked_send = {revision, mode}
        send_marked(mode, tabs)
      end
    end

    # Each mode, with why this set cannot use it. Separately is always there: a tab that cannot
    # go is counted and the rest still do.
    private def send_card_rows(tabs : Array(RepeaterTab)) : Array(RepeaterSendCard::Row)
      group = build_send_group(tabs)
      why = group.is_a?(String) ? group : nil
      race = group.is_a?(SendGroup) ? "a race: all fire together (#{RepeaterController.race_transport(group.plan)})" : "a race: all fire together"
      framed = group.is_a?(SendGroup) && group.plan.field_framed? ? "HTTP/1.1 only, and these use #{group.plan.http_version}" : nil
      pair = tabs.size == 2 ? why : "compares exactly 2 sub-tabs"
      pair ||= "a run is already in flight" if timing_running?
      [
        RepeaterSendCard::Row.new(:separately, 's', "Separately", "each on its own connection"),
        RepeaterSendCard::Row.new(:one_connection, 'o', "One connection", "one after another, left to right", why || framed),
        RepeaterSendCard::Row.new(:at_once, 'a', "At once", race, why),
        RepeaterSendCard::Row.new(:timing, 't', "Timing A vs B", "which of the two answers slower", pair),
      ]
    end

    private def send_marked(mode : RepeaterSendCard::Mode, tabs : Array(RepeaterTab)) : Nil
      open = tabs.select { |t| @repeaters.any?(&.view.same?(t.view)) }
      case mode
      in .separately? then send_repeater_tabs(open)
      in .one_connection?, .at_once?, .timing?
        # A peer closed one behind the card: the rest are not the group that was picked.
        if open.size < tabs.size
          @host.status("a marked sub-tab was closed meanwhile — nothing was sent")
        else
          mode.timing? ? start_timing(open) : send_as_group(mode, open)
        end
      end
    end

    # The batch arm of ^R. Continue-and-report, like every other batch here: a tab already in
    # flight or refused by scope is counted and the rest still go. The per-send status lines
    # the drain writes then take over — this one says what was actually started.
    private def send_repeater_tabs(tabs : Array(RepeaterTab)) : Nil
      sent = 0
      tabs.each do |t|
        t.view.sent_marked = send_repeater_tab(t, quiet: true)
        sent += 1 if t.view.sent_marked?
      end
      @host.status(sent == tabs.size ? "sending#{sending_as} → #{sent} sub-tabs…" : "sending#{sending_as} → #{sent} of #{tabs.size} sub-tabs (the rest were in flight or refused)", :busy)
    end

    # Send ONE session. Returns whether a round-trip was actually started, so the batch can
    # count. `quiet` suppresses the per-send "sending…" line, which in a batch would be N
    # toasts of which only the last survives.
    private def send_repeater_tab(tab : RepeaterTab, quiet : Bool = false, slot_overlay : Bool = true) : Bool
      return false unless (view = tab.view).loaded?
      land_answer(view)
      # Before the preparation below, all of which edits HTTP/1.1 text.
      return send_field_list_tab(tab, quiet) if view.field_list_mode?
      settle_editor(view)
      if view.inflight? # one outstanding round-trip per view — don't pile up fibers on ^R mashing
        @host.status(in_flight_line(view)) unless quiet
        return false
      end
      view.terminate_head_in_editor # the head terminator ^R adds, in the saved row too (headless sends the row as written)
      return send_ws_tab(tab) if view.ws_mode?
      # A §…§ marker's `¦chain` that can't run refuses the send here rather than putting the
      # raw, untransformed value on the wire (`RepeaterView#refuse_chains`, which calls the
      # shared `Fuzz::Plan.refuse_unrunnable_chains`). Reported in the tab's own status line,
      # like every other repeater refusal.
      begin
        wire = view.request_bytes
      rescue ex : Fuzz::ChainError
        @host.status("repeater: #{chain_refusal(ex)}")
        return false
      end
      # The event-stream sink (#1631): a bound with no axis, so the stream reads until it ends
      # or `repeater_stop`, and the pane follows it meanwhile (`RepeaterView#live_tick`).
      live = Repeater::LiveBody.new
      return false unless plan = repeater_plan(view, [wire], http2: view.http2?, http3: view.http3?, sse: Repeater::StreamBound.new(live: live),
                            slot_overlay: slot_overlay)
      dispatch_send(tab, plan, live, quiet)
    end

    # Put an answer `view` is still owed on screen before its next send starts. A send fiber
    # clears `inflight` as it hands its result over, so a second `^R` can arrive before the run
    # loop has drained the first answer. That answer then landed on the new send: it dropped the
    # new send's stream sink, leaving nothing for Stop to end, and Past sends paired it with the
    # new request.
    private def land_answer(view : RepeaterView) : Nil
      return if view.inflight? || !view.answer_undrawn?
      @refusal_applied = true if drain_results
    end

    # The edits every send owes the visible request before it reads it.
    private def settle_editor(view : RepeaterView) : Nil
      view.commit_chain_pane         # flush an in-progress CHAIN-pane edit so ^R can't send stale bytes (matches the SEND-chip click)
      view.sync_host_to_target_once  # ^R defers past exit_target_insert!, so mirror a fresh ^N tab's target into Host here too (one-shot)
      view.downgrade_h2_request_line # a request line pasted from an h2 view can't ride this h1 socket (origins answer 400)
    end

    # `^R` on a field-list tab: the document parsed, or the reason it is not a list and nothing
    # on the wire. `Plan` sends the fields as written, whatever they hold.
    private def send_field_list_tab(tab : RepeaterTab, quiet : Bool) : Bool
      view = tab.view
      if view.inflight?
        @host.status(in_flight_line(view)) unless quiet
        return false
      end
      list = view.field_list
      if list.is_a?(String)
        @host.status("field list: #{list} — nothing was sent")
        return false
      end
      live = Repeater::LiveBody.new
      return false unless plan = repeater_plan(view, [] of Bytes, http2: view.http2?, http3: view.http3?,
                            sse: Repeater::StreamBound.new(live: live), list: list)
      dispatch_send(tab, plan, live, quiet)
    end

    # The flight half every single HTTP send shares: save, refuse or launch. Returns whether a
    # round-trip started.
    private def dispatch_send(tab : RepeaterTab, plan : Repeater::Plan, live : Repeater::LiveBody, quiet : Bool) : Bool
      view = tab.view
      results = @repeater_results
      save_repeater_tab(tab) # persist the request we're about to send (before it goes inflight)
      # The request half of the pair the drain is about to complete, digested HERE because the
      # drain runs a round-trip later and the tab may have been typed into since — which is
      # precisely the drift this records. Over the bytes the save above put in the row
      # (`RepeaterView#request_text`), not `plan.wire_bytes`: see `Evidence.request_digest`.
      sent_digest = Evidence.request_digest(view.request_text.to_slice)
      view.sent_request = sent_request_of(view)
      if reason = plan.refusal
        apply_refusal { view.apply(Repeater::Result.new(Bytes.new(0), nil, nil, 0_i64, reason), remember: false) }
        @host.status("repeater: #{reason}")
        return false
      end
      view.inflight = true
      view.live_begin(live)
      sni = plan.sni # custom TLS SNI host (nil → present the dialed host)
      @host.status("sending#{view.field_list_mode? ? "" : sending_as} → #{plan.host}:#{plan.port}#{sni ? " (SNI #{sni})" : ""}…", :busy) unless quiet
      # Read live so a toggle in Settings takes on the very next ^R, and read on the UI fiber
      # so the send fiber captures a decision rather than racing one.
      record_store = history_record_store
      record_ref = tab.db_id.try(&.to_s)
      sent_at = Time.utc.to_unix_ms * 1000_i64
      # Off the UI fiber: a round-trip can block up to 30s. The fiber touches only these
      # captured locals + the inflight flag — and hands the Result back through the
      # channel; the run loop applies it (see #drain_results).
      launch_send_fiber(view, plan, results, record_store, record_ref, sent_at, sent_digest, live)
      true
    end

    # Stop (#1631): end the active sub-tab's send in flight. An event stream keeps the events
    # read so far and lands as a success through `drain_results`; any other response is cut
    # off like a dropped connection.
    def repeater_stop : Nil
      unless stoppable?
        @host.status("nothing to stop — no send in flight on this sub-tab")
        return
      end
      current_view.try(&.live).try(&.stop)
      @host.status("stopping…", :busy)
    end

    # Follow redirect: ONE hop off the front tab's 3xx, then sent like `^R` (so Past sends…,
    # History recording and the diff see it as any send). The hop replaces the request as one
    # undoable edit and, when it leaves the origin, TARGET. A refusal changes nothing. A hop that
    # leaves the site goes without the request's credential headers AND without the active session
    # slot's overlay — a slot is the identity for the origin the operator named (DESIGN.md §7,
    # 2026-11-29). In flight, the same answer `^R` gives.
    def repeater_follow_redirect : Nil
      return unless (tab = current_repeater_tab) && (view = tab.view).loaded?
      if view.inflight?
        @host.status(in_flight_line(view))
        return
      end
      land_answer(view) # the hop is off the newest answer
      hop = view.redirect_hop
      # The gate is asked before the tab changes: past this line the hop's request is in the
      # editor and, saved, in the row.
      refused = hop.is_a?(String) ? hop : outbound.send_block(hop.scheme, hop.host, hop.target, hop.port)
      if hop.is_a?(String) || refused
        @host.status("follow redirect: #{refused}")
        return
      end
      # Once a hop left the site without the slot, the hops after it on that origin go without
      # it too — each is same-origin to the one before, which is not the origin the slot is for.
      slot_off = !hop.credentials_kept || view.redirect_slot_withheld?
      slot = slot_off ? Gori::Env.active_slot_name : nil
      withheld = hop.dropped + (slot ? ["slot #{slot}"] : [] of String)
      note = withheld.empty? ? nil : "#{withheld.join(", ")} not carried"
      view.apply_redirect_hop(hop, note, slot_withheld: slot_off)
      unless send_repeater_tab(tab, quiet: true, slot_overlay: !slot_off)
        view.redirect_note = nil # the send's own refusal is on the status line; nothing landed
        return
      end
      @host.status("following #{hop.status} → #{hop.url}#{note.try { |n| " · #{n}" }}…", :busy)
    end

    # A second send on a tab whose first is still out, with the key that ends that one when
    # there is something to end (`stoppable?`).
    private def in_flight_line(view : RepeaterView) : String
      stop = view.live ? Hotkeys.expand_menu_paths(@host.session.registry, " · {space:repeater.stop} stops it") : "…"
      "repeater already in flight#{stop}"
    end

    # The front tab's last answer is a redirect the verb can take a hop off.
    def redirect_followable? : Bool
      !!current_view.try(&.redirect_followable?)
    end

    # A single HTTP send is in flight on the front sub-tab: the one `repeater_stop` can end. A
    # tab's sink outlives nothing but its own send (`RepeaterView#apply` drops it).
    def stoppable? : Bool
      !!(v = current_view) && v.inflight? && !v.live.nil?
    end

    # The flight half of a send, split from the decide half above so each reads as one
    # thing. Every argument is a captured local: the fiber must never read a controller ivar
    # (the same rule the minimize and ws fibers follow), and `results` in particular is
    # passed in so a channel replaced by a project switch cannot be picked up mid-flight.
    private def launch_send_fiber(view : RepeaterView, plan : Repeater::Plan,
                                  results : Channel({RepeaterView, Repeater::Result, String?, String?}),
                                  record_store : Store?, record_ref : String?, sent_at : Int64,
                                  sent_digest : String, live : Repeater::LiveBody) : Nil
      started = Time.instant
      cancel = -> { live.stopped? }
      spawn(name: "gori-repeater") do
        # The bytes the socket gets, taken ONCE and sent as-is. `view.request_bytes` is the
        # assembled DRAFT; this is the message, with the send seam's passes applied (the
        # session slot's before-send refresh, the `$NAME` binding pass and the slot's header
        # overlay). The History recorder writes THIS slice, so the row is the request that went
        # out rather than a second run of a seam whose binding values can rotate between two
        # reads — which is why `Repeater::HistoryRecord` takes `wire` as a required argument.
        #
        # On THIS fiber and not the UI one (#1233): `wire` may run the slot's refresh steps
        # first, and those are network round-trips the event loop must not wait on. The plan
        # was built from the draft on the UI fiber, so the bytes are the ones the operator sent.
        sent_wire = Bytes.empty
        # The project budget's slot before the wire pass (#1601), so a wait for the rate cannot
        # age a `$GEN` mint. Its refusal never left gori, so it records no History row.
        budget_refusal = plan.admit(cancel)
        result = begin
          if budget_refusal
            Repeater::Engine.error(budget_refusal, started)
          else
            sent_wire = plan.wire_bytes
            # Marked from the bytes the socket is about to get — the drain cannot recompute it,
            # because by the time the answer lands the editor may have been typed into. This
            # branch is already past `ws_mode?`, so a framed handshake (which
            # `WsEngine.build_handshake` re-terminates on every send) never reaches it and is never
            # accused; `!plan.field_framed?` is the other half of the same rule, because an h2 or
            # h3 send re-encodes this text as a field list that never carried the missing line.
            # See `CLI::Run.unterminated_head?`. #1075.
            view.sent_head_unterminated = !plan.field_framed? && !Env.head_terminated?(sent_wire)
            view.sent_wire = sent_wire
            plan.send_wire(sent_wire, cancel, admitted: true)
          end
        rescue ex
          # `Repeater::Engine.send` rescues its own transport failures, so anything escaping
          # here is a bug — and an unrescued raise in `spawn` kills just this fiber while
          # printing to STDERR, which under the TUI is the alternate screen (#411). The pane
          # would then sit there having said "sending…" with no answer ever arriving. Hand
          # the failure back as an errored Result, which the pane already knows how to show.
          ::Log.error(exception: ex) { "repeater send fiber died" }
          Repeater::Engine.error(ex.message || "repeater send error", started)
        end
        # Recorded HERE, on the send fiber, and BEFORE the hand-off: `Store#insert_flow` blocks
        # on the writer fiber's reply, and the UI fiber must never wait on a writer a live
        # capture may be holding. Recorded whatever the outcome — an error flow is evidence
        # too, and it is the same call MCP `send_request` makes for a send that failed.
        record_note = record_store.try do |st|
          RepeaterController.record_send(st, plan, result, sent_at, sent_wire, record_ref) unless budget_refusal
        end
        # Non-blocking hand-off: if the user already left the project the channel is
        # orphaned, so drop the late result instead of blocking this fiber forever. Sized to
        # the largest batch one ^R can start (see the channel's construction), so a full
        # buffer can only mean that, never backpressure from a marked-set send.
        select
        when results.send({view, result, record_note, sent_digest})
        else
        end
      ensure
        # Clear HERE (not in the drain) — a dropped late send never reaches the drain,
        # which would otherwise leave the flag stuck and wedge re-send.
        view.inflight = false
      end
    end

    # Hard ceiling on a single minimize's total network sends (calibration + probes). A
    # request with a huge header/param set can't blast the origin — the CappedBackend

    # "Minimize request" (Space → M): strip cosmetic headers, tracking-cookie crumbs and
    # unused query/body params from the current request while keeping the response
    # essentially unchanged (Caido-"squash"-style). It fires many probe sends, so it runs as
    # a BACKGROUND job (bottom-bar spinner + completion notification) and writes the trimmed
    # request back into the editor when done. One minimize at a time, per project.
    def repeater_minimize : Nil
      return unless (tab = current_repeater_tab) && (view = tab.view).loaded?
      # `minimize_refusal`, not a predicate + a sentence of our own: the view owns BOTH the
      # predicate and the wording (nil = minimizable), so the two cannot drift. The old
      # sentence here named hex/gRPC/WS/decode and §markers, and answered none of the three
      # problems for a tab that holds several requests.
      if reason = view.minimize_refusal
        @host.status("minimize: #{reason}")
        return
      end
      if view.inflight? || @minimize_job
        @host.status("repeater busy — one send/minimize at a time")
        return
      end
      view.commit_chain_pane
      # Minimize dials `Fuzz::Sender` directly rather than through `Repeater::Plan`, by
      # design, so the builder's dial-tuple refusal never runs for it and this is the only
      # place that check can happen (#524). Before `parse_target`, which expands: an
      # unresolved `$HOST` survives as the literal host and would otherwise be reported as an
      # invalid target naming no variable.
      #
      # The REQUEST is no longer checked at all — a `$NAME` with no value is a literal string
      # on the wire everywhere now (see `Env::Escape`). Only the TARGET and SNI are refused;
      # the CLI and MCP minimize paths carry the same two checks.
      # `deferred: nil`, as on every other dial tuple: a target or SNI runs the env pass
      # alone, so a `$BIND.X` there is never resolved and must be reported, bound or not.
      env_names = Env.unresolved(view.target, deferred: nil) |
                  (view.sni_override.try { |s| Env.unresolved(s, deferred: nil) } || [] of String)
      unless env_names.empty?
        # `unresolved` already answers QUALIFIED under the namespaced grammar, so the list needs
        # the ENV namespace only as the fallback a bare name takes.
        @host.status("minimize: #{Tui.unresolved_env_status(Env.token_list(env_names, ns: Env::Namespace::Env))}")
        return
      end
      scheme, host, port = view.parse_target
      if why = minimize_target_refusal(view, scheme, host)
        @host.status(why)
        return
      end
      save_current_repeater # persist the request we're about to minimize
      # Everything the background fiber needs, captured as plain locals — it must never
      # touch @editor / the store. `resolve` mirrors request_bytes' plain-text branch:
      # env-expand → Content-Length resync (only when Auto-CL is on).
      text = view.request_text
      auto_cl = view.auto_content_length?
      # `evidence` here is the same call `expanded_text_to_bytes` makes: on a captured
      # request the CRLF promotion is still owed to the wire, the `$KEY` substitution is not.
      # Minimize sends up to SEND_CAP probes derived from these bytes, so a substitution here
      # is the ^R defect multiplied — and it would also make the minimizer's verdict a
      # verdict about a request the operator never captured.
      evidence = view.evidence?
      resolve = ->(t : String) do
        raw = evidence ? Env.normalize_wire(t) : Env.expand_wire(t)
        auto_cl ? Repeater::FlowRequest.resync_content_length(raw) : raw
      end
      # Minimize dials Fuzz::Sender directly (many capped probe sends) rather than through
      # Repeater::Plan, so the two things the builder would have applied are threaded by hand:
      # the project's host overrides (#367 — without them this path resolves the target for
      # real while ^R honours the operator's pin), and `Env.expand` over the SNI, which the
      # CLI and MCP minimize paths have always done and this one did not.
      #
      # And `evidence:` — the third. The `resolve` proc above already acts on it, and the
      # comment on it already says the `$KEY` substitution is not owed to captured bytes; the
      # SESSION-BINDING substitution lives one seam later, inside `Fuzz::Sender`, and ran
      # regardless. This is the most exposed of the three minimize surfaces because a live TUI
      # holds bound bindings continuously, which is the normal state and not the exceptional
      # one. See `Fuzz::Sender#evidence?`.
      # Keep-alive — see the CLI twin in `cli/run/repeater_minimize.cr` for why a sequential
      # bisection is precisely the shape that pays for it. Closed in the fiber's ensure below.
      ob = outbound
      backend = Fuzz::CappedBackend.new(
        Fuzz::Sender.new(Fuzz::Origin.new(scheme, host, port), ob, view.http2?, # never true beside http3
          !@host.session.config.insecure_upstream?,
          view.sni_override.try { |s| Env.expand(s).presence }, timeout: 10.seconds,
          overrides: @host.session.host_overrides, evidence: evidence,
          # …and the tab's own TLS fingerprint (#844). A minimize is a SEND path — up to
          # SEND_CAP probes at the origin — so it has to dial the handshake the tab dials, or
          # every candidate is judged by an answer the tab will never get: an origin that
          # 403s a bare OpenSSL hello (which is the reason to set a preset at all) refuses
          # them uniformly, the bisection reads that as "every header is removable", and
          # `--apply` then rewrites the stored request from responses no real send produced.
          tls_preset: view.tls_preset,
          keep_alive: true, idle_conns: 1, http3: view.http3?),
        Repeater::Minimize::SEND_CAP)
      job = @host.jobs.start(:minimize, view.summary, goto: Jobs::Goto.new(:repeater, tab.db_id))
      @minimize_job = {view, job, text} # `text` is the snapshot the run minimizes; see apply_minimize_report
      # Captured as a local for the fiber (which must never read a controller ivar) AND kept on
      # the controller, so close_repeater_at / stop_all can reach the run they just ended.
      stop = @minimize_stop = Repeater::Minimize::Stop.new
      ob.halt = -> { stop.stopped? } # a stop also ends a wait for the project budget
      events = @minimize_events
      @host.status("minimizing #{view.summary} in the background — watch the bottom bar / notifications")
      spawn(name: "gori-minimize") do
        report = Repeater::Minimize.run(text, auto_cl: auto_cl, resolve: resolve, backend: backend, stop: stop) do |progress|
          select # progress pings are droppable — the terminal Report is not
          when events.send({view, progress})
          else
          end
        end
        events.send({view, report})
      rescue ex
        events.send({view, Repeater::Minimize::Report.new(
          text, [] of Repeater::Minimize::Removed, 0, true, "minimize failed: #{ex.message}")})
      ensure
        backend.close # release the keep-alive pool's parked socket
      end
    end

    # The Protocol… "Live session (keep open)" toggle (#1630), `␣Po`. ON arms keep-open mode:
    # `^R` connects and holds the socket open, and `↵` / `^R` then send on it. OFF disconnects
    # an open socket (spawned close) and `^R` goes back to the scripted one-shot send.
    def repeater_toggle_ws_session : Nil
      return unless (tab = current_repeater_tab) && (view = tab.view).loaded?
      # Disconnect is always reachable while a socket is open, even after a `^V` transport flip
      # left WS mode (#1630): close it and disarm keep-open.
      if view.ws_connected?
        view.toggle_ws_keep_open if view.ws_keep_open? && view.ws_mode?
        ws_session_disconnect(view)
        return
      end
      unless view.ws_mode?
        @host.status("a live session is for WebSocket tabs — switch transport to WebSocket first")
        return
      end
      if view.toggle_ws_keep_open
        @host.status(Hotkeys.expand_menu_paths(@host.session.registry,
          "live session on — {space:repeater.send} connects and keeps the socket open; toggle off to disconnect"), :done)
      else
        @host.status("live session off — #{send_key} sends the scripted one-shot again")
      end
    end

    # Flip the Engine.IO heartbeat auto-reply (Protocol… `b`). Takes effect at the next connect.
    def repeater_toggle_ws_heartbeat : Nil
      return unless view = current_view
      unless view.ws_mode?
        @host.status("the heartbeat is for WebSocket tabs")
        return
      end
      on = view.toggle_ws_heartbeat
      @host.status(on ? "Engine.IO heartbeat: on — the session answers `2` with `3` (next connect)" \
                         : "Engine.IO heartbeat: off")
    end

    # Dial + upgrade off the UI fiber (the connect blocks), then hand the opened session and
    # its handshake back through @ws_open_results. Mirrors `ws_repeater_send`'s fiber/inflight
    # discipline; the gate is the handshake's, and the session carries a per-send re-gate.
    private def ws_session_connect(tab : RepeaterTab) : Bool
      view = tab.view
      return false unless plan = repeater_plan(view, [view.ws_upgrade_bytes])
      if reason = plan.refusal
        @host.status("ws session: #{reason}")
        return false
      end
      save_repeater_tab(tab) # persist the handshake + frames before we go inflight, as the scripted arm does
      keep_key = view.ws_keep_key?
      auto_replies = view.ws_auto_replies
      results = @ws_open_results
      view.inflight = true
      # The dial's cancel cell, captured by the fiber and tracked so a project-level exit can
      # flip it (#1630). The fiber reads it as a local, never a controller ivar.
      flag = [false]
      @ws_connect_flags << flag
      @host.status("connecting → #{plan.host}:#{plan.port} (#{view.ws_heartbeat? ? "Engine.IO heartbeat on" : "no heartbeat"})…#{unrecorded_note("WebSocket")}", :busy)
      spawn(name: "gori-ws-connect") do
        # The per-send Layer-2 re-check the session runs before every operator frame (#1630),
        # wired exactly as MCP's `ws_session_open` does it: `plan.refusal` is `Outbound#send_block`
        # (Sandbox + its throttled scope reload), with no budget side effect, so an already-open
        # socket honours a Sandbox the operator turns on mid-session. An exclude alone passes it,
        # as it passes any hand-authored send (DESIGN.md §3). `cancel` bounds the dial and lets a
        # project exit abort it.
        opened = plan.open_ws(keep_key, auto_replies, -> { flag[0] }, gate: -> { plan.refusal })
        # The exit flipped the cell after the dial finished: close the socket here rather than
        # hand back a session nothing will drain. `stop_all` already discarded `@ws_connect_flags`,
        # so the leaked cell goes with the controller — nothing to reap.
        if flag[0]
          opened.session.try { |s| s.close rescue nil }
          next
        end
        # A BLOCKING send, so every connect outcome reaches the drain — the ONLY place that reaps
        # `flag` from `@ws_connect_flags` — even past a full buffer; this background fiber parks.
        results.send({view, opened, flag})
      rescue ex
        ::Log.error(exception: ex) { "ws session connect fiber died" }
        # A session the dial already opened is handed to no one: close it here.
        opened.try(&.session).try { |s| s.close rescue nil }
        # Hand a nil-session refusal to the drain so it reaps `flag` and clears inflight; a
        # blocked send here means the controller is tearing down, where the cell goes with it.
        begin
          results.send({view, Repeater::WsSession::Opened.refused(
            "the connect failed (#{ex.message.presence || ex.class.name})"), flag})
        rescue
          view.inflight = false
        end
      end
      true
    end

    # Disconnect: spawn the blocking `close` off the UI fiber. The view keeps its session
    # reference so the final transcript and close reason stay up (the reader marks it closed
    # and the live tick draws the footer).
    private def ws_session_disconnect(view : RepeaterView) : Nil
      s = view.ws_session
      unless s && !s.closed?
        @host.status("not connected")
        return
      end
      @host.status("disconnecting…", :busy)
      # `close` blocks (CLOSE grace + write timeout) and already swallows its own IO errors; the
      # `rescue nil` is the TUI's spawn-rescue rule — a raise on a background fiber would land on
      # the alternate screen (#411). The view keeps its reference so the final transcript stays.
      spawn(name: "gori-ws-disconnect") { s.close rescue nil }
    end

    # Spawn the (blocking) close of a tab's live WebSocket session and drop the view's
    # reference (#1630). Shared by per-tab close and the project-level exits, which unwind the
    # view anyway — so unlike `ws_session_disconnect` it does not keep the reference.
    private def close_live_ws(view : RepeaterView) : Nil
      return unless s = view.ws_session
      spawn(name: "gori-ws-close") { s.close rescue nil }
      view.end_ws_session
    end

    # `^R` on a WebSocket tab. Keep-open mode (#1630): connect and hold the socket, then send
    # every MESSAGES line on it — no new dial. Otherwise the scripted one-shot send, unchanged.
    # Returns whether anything was started, as `send_repeater_tab` does.
    private def send_ws_tab(tab : RepeaterTab) : Bool
      view = tab.view
      return ws_repeater_send(tab) unless view.ws_keep_open?
      return ws_send_all_lines(tab) if view.ws_connected?
      return ws_session_connect(tab) unless view.inflight?
      @host.status("still connecting…")
      false
    end

    # `^R` while a live session is open (#1630): send every MESSAGES line, in order, on the SAME
    # socket — no new dial. Each sent line gets a `✓ ss.mmm` mark.
    private def ws_send_all_lines(tab : RepeaterTab) : Bool
      view = tab.view
      lines = view.ws_all_messages
      if lines.empty?
        @host.status("no messages to send — type one in the MESSAGES pane")
        return false
      end
      ws_send_text_lines(view, lines)
    end

    # `↵` on the MESSAGES pane while live: send just the cursor line (#1630).
    def repeater_ws_send_cursor : Nil
      return unless (tab = current_repeater_tab) && tab.view.ws_connected?
      ws_send_text_lines(tab.view, [tab.view.ws_cursor_message])
    end

    # Send the MESSAGES cursor line as a BINARY frame, the line read as hex (#1630) — the
    # palette's other half of `^R`'s text send.
    def repeater_ws_send_binary : Nil
      return unless (tab = current_repeater_tab) && (s = tab.view.ws_session) && !s.closed?
      idx, line = tab.view.ws_cursor_message
      decoded = RepeaterView.ws_hex(line)
      unless decoded
        @host.status("not valid hex — a binary WS frame takes hex bytes on the cursor line (e.g. 48656c6c6f)")
        return
      end
      tab.view.mark_ws_sent(idx)
      @host.status("sending on the socket (binary #{decoded.size}b)…", :busy)
      spawn(name: "gori-ws-send") do
        # A refused send ENDS the session inside `WsSession#send`; the live tick then draws the
        # close reason, so this fiber touches neither host nor view (the rule at #apply_refusal)
        # — it only logs for a trace.
        if reason = s.send(tab.view.ws_live_binary_msg(decoded))
          ::Log.info { "ws binary send refused: #{reason}" }
        end
      rescue ex
        ::Log.error(exception: ex) { "ws binary send fiber died" }
      end
    end

    # Write one or more MESSAGES lines as TEXT frames on the open socket, in order, from ONE
    # fiber (so `^R`'s batch keeps its order — the write lock serialises, but a fiber per line
    # would not). Off the UI fiber: a write can block if the peer stopped reading. A refused
    # send (a mid-session scope/Sandbox change) ends the session inside `WsSession#send`; the
    # live tick then draws the close reason. The marks go on now, on the UI fiber.
    private def ws_send_text_lines(view : RepeaterView, lines : Array({Int32, String})) : Bool
      s = view.ws_session
      unless s && !s.closed?
        @host.status("not connected — turn on the live session and #{send_key} to connect first")
        return false
      end
      texts = lines.map(&.[1])
      if why = view.ws_env_refusal(texts)
        @host.status(why)
        return false
      end
      lines.each { |(idx, _)| view.mark_ws_sent(idx) }
      @host.status(texts.size == 1 ? "sending on the socket…" : "sending #{texts.size} lines on the socket…", :busy)
      spawn(name: "gori-ws-send") do
        # A refused send ENDS the session inside `WsSession#send`; the live tick then draws the
        # close reason, so this fiber touches neither host nor view (the rule at #apply_refusal)
        # — it only logs for a trace.
        texts.each do |text|
          if reason = s.send(view.ws_live_text_msg(text))
            ::Log.info { "ws text send refused: #{reason}" }
            break
          end
        end
      rescue ex
        ::Log.error(exception: ex) { "ws text send fiber died" }
      end
      true
    end

    # The active sub-tab has an open WebSocket live session: what `repeater_ws_send_binary` and
    # `repeater.ws-send-binary`'s `available?` gate read.
    def ws_session_connected? : Bool
      !!current_view.try(&.ws_connected?)
    end

    # Number of in-flight dials still tracked for cancellation (#1630). Test seam: the drain must
    # drop each connect's cell by identity, so concurrent dials don't under-track one another.
    def ws_pending_connects : Int32
      @ws_connect_flags.size
    end

    # The LIVE status bar (#1630): a `LIVE` chip · URL · ↑sent ↓recv · duration · the live-key
    # hints. The Protocol toggles read as chips (`␣Po`, `␣Pb`) via `Hotkeys.menu_chip`, the
    # tight-hint spelling AGENTS.md requires — never a literal letter. `↵` is a fixed key, its
    # glyph. Refreshed on connect and on every live tick.
    private def ws_emit_live_status(view : RepeaterView) : Nil
      s = view.ws_session || return
      out, recv = view.ws_counts
      if reason = s.close_reason
        @host.status("closed#{s.close_code.try { |c| " #{c}" }} · #{reason} · ↑#{out} ↓#{recv}", :error)
        return
      end
      reg = @host.session.registry
      dropped = s.dropped > 0 ? " · +#{s.dropped} dropped" : ""
      hints = "⏎ send line · #{Hotkeys.menu_chip(reg, "repeater.toggle-ws-session")} disconnect · " \
              "#{Hotkeys.menu_chip(reg, "repeater.toggle-ws-heartbeat")} heartbeat"
      @host.status("LIVE #{view.target} · ↑#{out} ↓#{recv} · open #{view.ws_open_duration_label}#{dropped} · #{hints}", :busy)
    end

    # WebSocket repeater: re-do the handshake and fire the editor's messages off the UI
    # fiber (a round-trip can block on the drain idle-timeout), handing the transcript
    # back through @ws_results. Mirrors repeater_send's fiber/inflight discipline.
    private def ws_repeater_send(tab : RepeaterTab) : Bool
      view = tab.view
      # Drop any prior live session (#1630): it may be a closed one still referenced, and
      # `ws_transcript_lines` prefers the live ring over the scripted result — so without this
      # the scripted transcript (or a reconnect error) is applied but never shown, and the pane
      # keeps the old "✗ closed" transcript. Scripted and live are mutually exclusive.
      view.end_ws_session
      results = @ws_results
      return false unless plan = repeater_plan(view, [view.ws_upgrade_bytes])
      if reason = plan.refusal
        # Inline, not through @ws_results — see the invariant on #apply_refusal.
        apply_refusal { view.apply_ws(Repeater::WsEngine::Result.new(Bytes.new(0), [] of Repeater::WsEngine::Message, 0_i64, reason)) }
        @host.status("ws repeater: #{reason}")
        return false
      end
      if why = view.ws_env_refusal
        @host.status(why)
        return false
      end
      messages = view.ws_out_messages
      keep_key = view.ws_keep_key?
      # Persist the edited handshake + frames BEFORE the send goes inflight, exactly as the
      # HTTP arm does: the drain writes this send's response onto the row afterward
      # (`update_repeater_response`), so without a save first the row keeps the OLD handshake
      # and frames beside the NEW response — the mismatched pair `get_repeater` /
      # `gori run repeater send <id>` then read back until some later save-on-leave, and a
      # crash before that loses the edit.
      save_repeater_tab(tab)
      # The same digest the HTTP arm takes, for the same reason and over the same bytes: the
      # save above is what the row now holds, and the drain writes this handshake's response
      # onto it after a round-trip the operator can type through.
      sent_digest = Evidence.request_digest(view.request_text.to_slice)
      view.sent_request = sent_request_of(view)
      view.inflight = true
      # WebSocket sends are not written to History, and the CLI draws the same line
      # (`--record-history is HTTP-only`): a socket's evidence is its frame transcript, which
      # the repeater session already keeps, and a flow row would hold a handshake and nothing else.
      @host.status("ws sending → #{plan.host}:#{plan.port} (#{Gori.plural(messages.size, "msg")})…#{unrecorded_note("WebSocket")}", :busy)
      spawn(name: "gori-ws-repeater") do
        result = plan.send_ws(messages, Repeater::WsEngine::DEFAULT_IDLE, keep_key)
        select
        when results.send({view, result, sent_digest})
        else
        end
      rescue ex
        # Logged rather than handed back as a synthetic result: `WsEngine::Result` aggregates
        # a whole frame exchange, so fabricating one would put a shape on screen that no send
        # produced. The `ensure` below already un-wedges the pane; what this adds is that the
        # bug reaches gori.log instead of STDERR, which under the TUI is the alternate screen
        # (#411) — a garbled display was the only sign a send fiber had died.
        ::Log.error(exception: ex) { "ws repeater send fiber died" }
      ensure
        view.inflight = false
      end
      true
    end

    # The race and timing transport as the card and status lines name it: one QUIC packet on
    # h3, one TCP segment burst on h2, last-byte sync on h1.
    def self.race_transport(plan : Repeater::Plan) : String
      if plan.http3?
        "single-packet h3"
      elsif plan.http2?
        "single-packet h2"
      else
        "last-byte-sync h1"
      end
    end

    # A mode as the status line names it.
    private def group_name(mode : RepeaterSendCard::Mode) : String
      case mode
      in .separately?     then "separately"
      in .one_connection? then "one connection"
      in .at_once?        then "at once"
      in .timing?         then "timing"
      end
    end

    # The marked sub-tabs as ONE plan. The labels are their request lines.
    private record SendGroup, plan : Repeater::Plan, labels : Array(String)

    # What every member must share, and the word for each part. The group rides ONE Sender (h2 is
    # literally one connection, and the h1 form is held to the same shape), so a member whose
    # origin, transport, SNI or TLS preset differs would be silently sent under the first one's —
    # refuse instead of flattening it. [3]: the HTTP version, nil = h1.
    private alias GroupShape = {String, String, Int32, String?, String?, String?}
    private GROUP_SHAPE_PARTS = {"target", "target", "target", "HTTP version", "SNI", "TLS preset"}

    # The tabs as one group, or why they cannot be one. It writes no status and sends nothing:
    # the card asks it which modes to dim, and the send asks it again for what it sends.
    #
    # A per-tab plan resolves the origin (and validates the target / env / chains); the DRAFTS,
    # not those plans' wired bytes, are what the group's plan wires once — running the seam twice
    # is the non-idempotent bug `Sender#send_group` documents.
    #
    # The plan sends every member under the UNION of the captured members' literal sets
    # (`RepeaterView#evidence_send_literals`), empty for drafts. Each capture's `$words` (GraphQL
    # `$id`, Mongo `$ne`) differ, so equality would refuse two ordinary captures; a union only
    # ever holds MORE tokens literal, the verbatim side (P7).
    private def build_send_group(tabs : Array(RepeaterTab)) : SendGroup | String
      drafts = [] of Bytes
      labels = [] of String
      literals = Set(String).new
      shapes = [] of GroupShape
      sources = [] of Bool?
      tabs.each do |t|
        view = t.view
        if why = group_member_refusal(view)
          return "#{subtab_number(view)} #{why}"
        end
        draft = begin
          view.request_bytes
        rescue ex : Fuzz::ChainError
          return "#{subtab_number(view)}: #{chain_refusal(ex)}"
        end
        probe = build_plan(view, [draft], http2: view.http2?, http3: view.http3?)
        return "#{subtab_number(view)}: #{probe}" if probe.is_a?(String)
        drafts << draft
        labels << group_member_label(view, draft)
        shapes << {probe.scheme, probe.host, probe.port, probe.http_version, view.sni_override, view.tls_preset}
        sources << group_source(view, draft)
        literals.concat(view.evidence_send_literals) if view.evidence?
      end
      if differs = group_difference(shapes, sources)
        return "the sub-tabs differ in #{differs}"
      end
      first = tabs.first.view
      plan = build_plan(first, drafts, http2: first.http2?, http3: first.http3?, literals: literals,
        evidence: !sources.includes?(false))
      return plan if plan.is_a?(String)
      # One blocked member refuses them all: they share a connection, or they are one race.
      plan.refusal || SendGroup.new(plan, labels)
    end

    # Why one sub-tab cannot be part of a group, or nil. §…§ markers render through their ¦chain
    # on a send of the tab's own; a group cannot, so it would put the literal § bytes on the wire.
    private def group_member_refusal(view : RepeaterView) : String?
      case
      when !view.loaded?         then "has no request yet"
      when view.inflight?        then "is still in flight"
      when view.ws_mode?         then "is a WebSocket tab"
      when view.field_list_mode? then "is a field-list tab"
      when view.markers_active?  then "has §…§ markers, which only Separately renders"
      end
    end

    # Whose bytes a member holds (P7): true a capture with tokens of its own, false a typed
    # draft, nil a capture with no token, which goes out the same under either rule. The plan has
    # one `evidence:` flag, so a true beside a false would have the capture `$BIND`-expanded, or
    # the draft's tokens sent literally. The env pass is already behind `draft`: only the send
    # seam is left to read a token (`Repeater::DraftMarkers.same_as_draft?` is the headless form).
    private def group_source(view : RepeaterView, draft : Bytes) : Bool?
      return false unless view.evidence?
      Env.may_contain_tokens?(draft, Env::SEND_OWNS) ? true : nil
    end

    private def group_difference(shapes : Array(GroupShape), sources : Array(Bool?)) : String?
      first = shapes.first
      parts = GROUP_SHAPE_PARTS.each_with_index.compact_map do |(part, i)|
        part if shapes.any? { |s| s[i] != first[i] }
      end.to_a.uniq!
      parts << "source (captured or typed)" if sources.includes?(true) && sources.includes?(false)
      parts.empty? ? nil : parts.join(" and ")
    end

    # The marked tabs as one group, settled and built again: the card only looked. nil after the
    # reason is on the status line.
    private def settled_group(mode : RepeaterSendCard::Mode, tabs : Array(RepeaterTab)) : SendGroup?
      tabs.each do |t|
        next if t.view.inflight? || t.view.field_list_mode? || !t.view.loaded?
        settle_editor(t.view)
        t.view.terminate_head_in_editor
      end
      group = build_send_group(tabs)
      return group if group.is_a?(SendGroup)
      @host.status("#{group_name(mode)}: #{group} — nothing was sent")
      nil
    end

    # Send the marked sub-tabs as ONE group: over one keep-alive connection in strip order (the
    # connection-reuse loop), or synchronized — last-byte sync over N connections on h1, the
    # single-packet attack over one on h2/h3 (#1236). Each answer lands in the tab that sent it.
    private def send_as_group(mode : RepeaterSendCard::Mode, tabs : Array(RepeaterTab)) : Nil
      tabs.each { |t| land_answer(t.view) }
      return unless group = settled_group(mode, tabs)
      plan = group.plan
      tabs.each { |t| save_repeater_tab(t) } # the rows the answers are stored on
      members = tabs.map do |t|
        view = t.view
        view.sent_request = sent_request_of(view)
        view.sent_head_unterminated = false # `settled_group` ended every head
        view.sent_wire = nil                # the sender builds each one inside the seam
        view.inflight = true
        view.sent_marked = true
        {view, Evidence.request_digest(view.request_text.to_slice)}
      end
      results = @group_results
      # Not recorded: `Sender#send_group` builds each request's wire INSIDE the seam, so there is
      # no per-request slice a recorder could be handed — and writing the drafts instead is
      # exactly the defect `HistoryRecord`'s required `wire` argument exists to prevent.
      @host.status("#{group_name(mode)}#{sending_as} → #{plan.host}:#{plan.port} · #{members.size} requests…#{unrecorded_note("group send")}", :busy)
      spawn(name: "gori-repeater-group") do
        started = Time.instant
        answers = begin
          mode.at_once? ? plan.send_race : plan.send_group
        rescue ex
          # The engines turn transport failures into results, so this is a bug — but every member
          # sits on "sending…" until an answer lands, so hand each one the failure.
          ::Log.error(exception: ex) { "repeater group send fiber died" }
          members.map { Repeater::Engine.error("send failed: #{ex.message}", started) }
        end
        select
        when results.send({mode, members.zip(answers).map { |(view, digest), result| {view, result, digest} }})
        else
        end
      ensure
        members.each { |(view, _)| view.inflight = false }
      end
    end

    # One member as the timing card names it: its request line (the first wire line). Scrubbed:
    # it is drawn through regexes that raise on a raw 0xff or on a character the 200-byte cut
    # split.
    private def group_member_label(view : RepeaterView, draft : Bytes) : String
      line = String.new(draft[0, {draft.size, 200}.min]).scrub.lines.first?.try(&.strip)
      line && !line.empty? ? line : view.label
    end

    # Whether a differential-timing run is in flight (its sub-tab is the one holding the lock).
    def timing_running? : Bool
      !!@timing_view.try(&.inflight?)
    end

    # esc while a run is in flight sets the cancel flag the fiber polls; `Timing.run` stops after
    # the current pair and analyzes what it has.
    def cancel_timing : Nil
      return unless timing_running?
      @timing_stop.try(&.stop)
      @host.status("timing: cancelling…", :busy)
    end

    # Compare the two marked sub-tabs' timing (#1246): "A" is the one further left. The run asks
    # how many pairs to send first.
    private def start_timing(tabs : Array(RepeaterTab)) : Nil
      return unless group = settled_group(:timing, tabs)
      views = tabs.map(&.view)
      subject = "#{group.labels.join("  vs  ")} → #{group.plan.host}:#{group.plan.port}"
      @host.prompt_timing_pairs(subject) { |pairs| launch_timing(views, group.plan, group.labels, pairs) }
    end

    # Fire the differential-timing run off the UI fiber. `Timing.run` sends the pair `iterations`
    # times, and each progress tick / the terminal report ride their own channels, drained by
    # `drain_results`. One run at a time (the view's inflight? gate), like a send.
    private def launch_timing(views : Array(RepeaterView), plan : Repeater::Plan, labels : Array(String),
                              iterations : Int32) : Nil
      view = views.first
      # One run at a time: a second pair used to start beside the first, and the first to finish
      # cleared the lock and could overwrite the other's pending report.
      if view.inflight? || timing_running?
        @host.status(timing_running? ? "a timing run is already in flight — esc to cancel it" : in_flight_line(view))
        return
      end
      view.inflight = true
      @timing_view = view
      @timing_members = views.dup
      stop = @timing_stop = Repeater::Minimize::Stop.new
      prog = @timing_progress
      done = @timing_done
      failed = @timing_failed
      mode = Repeater::Timing::Mode::Auto
      transport = RepeaterController.race_transport(plan)
      subject = timing_subject(plan, labels, transport, mode)
      @host.status("timing → #{plan.host}:#{plan.port} · #{iterations} pairs (#{transport}) · #{TIMING_CANCEL_HINT}…#{unrecorded_note("timing")}", :busy)
      spawn(name: "gori-repeater-timing") do
        rep = Repeater::Timing.run(plan, iterations: iterations, mode: mode,
          cancel: -> { stop.stopped? },
          progress: ->(n : Int32) {
            select
            when prog.send(n)
            else
            end
          })
        select
        when done.send({stop, rep, subject})
        else
        end
      rescue ex
        ::Log.error(exception: ex) { "repeater timing fiber died" }
        select
        when failed.send({stop, "timing failed: #{ex.message}"})
        else
        end
      ensure
        view.inflight = false
      end
    end

    private def timing_subject(plan : Repeater::Plan, labels : Array(String), transport : String,
                               mode : Repeater::Timing::Mode) : Repeater::Timing::Present::Subject
      Repeater::Timing::Present::Subject.new(
        a_label: labels[0]? || "A", b_label: labels[1]? || "B",
        origin: "#{plan.scheme}://#{plan.host}:#{plan.port}", transport: transport,
        mode: mode.to_s.underscore)
    end

    # esc cancels only on the Repeater tab (the shell leaves esc to every other tab's own keys),
    # and the status line is drawn on every tab, so it says where.
    TIMING_CANCEL_HINT = "esc in Repeater to cancel"

    # The finished timing report the shell should open as a card, taken once (cleared on read).
    def take_timing_report : {Repeater::Timing::Stats::Report, Repeater::Timing::Present::Subject}?
      r = @timing_report
      @timing_report = nil
      r
    end

    # Non-blocking drains for the timing channels, folded into drain_results.
    private def drain_timing : Bool
      applied = false
      loop do
        select
        when pairs = @timing_progress.receive
          if timing_running?
            @host.status("timing #{pairs} pairs… · #{TIMING_CANCEL_HINT}", :busy)
            applied = true
          end
        else
          break
        end
      end
      loop do
        select
        when triple = @timing_done.receive
          run, rep, subject = triple
          next unless @timing_stop.same?(run)
          @timing_stop = nil
          @timing_view = nil
          @timing_members.clear
          # Hand the report to the shell to open as a card (a controller cannot open an overlay).
          @timing_report = {rep, subject}
          @host.status("timing: #{rep.verdict.label} · #{rep.rationale}", rep.verdict.no_difference? ? :done : :warn)
          applied = true
        else
          break
        end
      end
      select
      when pair = @timing_failed.receive
        if @timing_stop.same?(pair[0])
          @timing_stop = nil
          @timing_view = nil
          @timing_members.clear
          @host.status(pair[1], :warn)
          applied = true
        end
      else
      end
      applied
    end

    def current_session_db_id : Int64?
      current_repeater_tab.try(&.db_id)
    end

    # Whether the active sub-tab still holds edits its row does not — true after a
    # `save_current_repeater` the store refused (project busy), which leaves the tab dirty.
    def current_session_dirty? : Bool
      !!current_repeater_tab.try(&.view.dirty?)
    end

    def index_for_db_id(id : Int64) : Int32?
      @repeaters.index { |t| t.db_id == id }
    end

    def reveal_session(id : Int64, activate : Proc(Nil)) : Bool
      return false unless idx = index_for_db_id(id)
      activate.call
      jump_subtab(idx)
      true
    end

    def db_id_at(idx : Int32) : Int64?
      @repeaters[idx]?.try(&.db_id)
    end

    # --- private helpers ---
    private def current_repeater_tab : RepeaterTab?
      return nil if @current_repeater_idx < 0 || @current_repeater_idx >= @repeaters.size
      @repeaters[@current_repeater_idx]
    end

    # " · $CTOK sent literally (evidence tab — not substituted)" when an EVIDENCE tab just
    # put a declared, BOUND session binding on the wire unresolved, or "" otherwise.
    #
    # `Sender#evidence?` suppresses `Env.expand_bindings` on a captured request on purpose —
    # a capture's `$filter` is a byte the origin saw, not a reference — and its own comment
    # accepts the cost as "the direction that can only be READ WRONG, never SENT wrong". That
    # holds for the SUBSTITUTION. It does not hold for the REPORT: `✓ sent → 200` with no
    # further word is gori claiming a clean send of bytes whose `$CTOK` the tab's OWN binding
    # hint shows a value for. So the expansion stays suppressed and the fact is stated.
    # The WebSocket twin, and it exists because the HTTP half of this sentence was the only
    # half wired. `Sender#send_ws` used to expand `$NAME` in the handshake UNCONDITIONALLY —
    # it carried its own copy of `wire`'s two passes — so an evidence WS tab was substituting
    # where the very same tab's HTTP send had stopped. Routing it through `wire` closed that,
    # and closing it makes this pane owe the operator the same sentence: `✓ ws sent: 3
    # received` alone is gori claiming a clean exchange over bytes whose `$CTOK` was withheld.
    #
    # Scans the HANDSHAKE and the out-frames together because on an evidence tab both are
    # withheld — `ws_out_messages` stamps every frame with the tab's own `@evidence`, so one
    # boolean is the honest answer here (the per-FRAME provenance the Sender reads matters
    # where the two populations mix, which in this pane they do not).
    #
    # TWO scans, and the split is the one thing this method now has to get right: the
    # HANDSHAKE is an HTTP head and goes through `Sender#wire`, which resolves an operator's
    # own name and withholds only the capture's (`evidence_literals`); the FRAMES do not —
    # `expand_messages` still withholds every name in a frame stamped `evidence`, because a
    # frame has no seed baseline of its own to tell the two populations apart. One scan over
    # both would name whichever rule the other half does not follow.
    private def ws_evidence_literal_note(view : RepeaterView) : String
      frames = String.build do |io|
        view.ws_out_messages_raw.each { |m| io.write(m.payload); io << '\n' }
      end
      names = RepeaterController.literal_bindings(view.evidence?, view.request_text,
        view.evidence_send_literals)
      names.concat(RepeaterController.literal_bindings(view.evidence?, frames, nil))
      names.uniq!.sort!
      return "" if names.empty?
      " · #{Env.token_list(names, ns: Env::Namespace::Bind)} sent literally (evidence tab — not substituted)"
    end

    private def evidence_literal_note(view : RepeaterView) : String
      names = RepeaterController.literal_bindings(view.evidence?, view.request_text,
        view.evidence_send_literals)
      return "" if names.empty?
      " · #{Env.token_list(names, ns: Env::Namespace::Bind)} sent literally (evidence tab — not substituted)"
    end

    # `self.` and pure so the rule is directly testable, the same reason
    # `MCP::Tools.send_error_code` is: what an operator is told about their own send hangs
    # off this predicate, and a Host double is not the thing worth building to pin it.
    #
    # Matched on the SPECIFIC declared name (`$CTOK`), not on the `$`+`[A-Za-z_]` shape,
    # which is why the whole request rather than the head alone is safe to scan — the same
    # argument `Env.expand_bindings` makes for scanning a body: a chance collision with a
    # declared name in binary bytes is a 2^-56 event, not the ~3-per-4KB one the head/body
    # split exists for. And these are exactly the bytes `expand_bindings` would have
    # rewritten, so the two cannot disagree about what was withheld. An UNBOUND declared
    # name is deliberately not reported: nothing would have been substituted for it on any
    # surface — evidence or draft — so there is no divergence to name.
    #
    # `literal` is WHICH of those names the seam actually withheld, and it is required for the
    # reason the seam's own argument is: an evidence tab resolves an operator's `$BIND.CTOK`
    # now (`Sender#evidence_literals`) and withholds only the names the capture arrived with,
    # so reporting every declared name in the buffer would say "sent literally" about the one
    # value gori DID substitute — the same divergence this note exists to close, pointed the
    # other way. nil means the caller has no per-name answer and the whole buffer is withheld:
    # a WS out-frame, and any future surface that sends captured bytes without a seed.
    def self.literal_bindings(evidence : Bool, text : String,
                              literal : Set(String)?) : Array(String)
      return [] of String unless evidence
      prefix = Gori::Settings.env_prefix
      return [] of String if prefix.empty?
      # The SPELLING the current grammar would have put on the wire — `$ENV.`-prefixed under
      # the namespaced one. Testing for `prefix + name` alone reported a `$SESSION` that is a
      # literal in namespaced mode as "withheld", and missed the `$BIND.SESSION` that is not.
      Env.binding_values.keys.select do |n|
        next false unless text.includes?(Env.spell(n, Env::Namespace::Bind))
        literal.nil? || literal.includes?(Env.literal_key(n, Env::Namespace::Bind))
      end.sort!
    end

    # The scope decision Repeater's direct sends (^R, WS, minimize) dial through.
    # Unlike ordinary proxied traffic these dial Repeater::Engine/H2Engine/WsEngine straight
    # from the TUI, bypassing ClientConn's per-request gate entirely; without a gate here,
    # Sandbox mode's "blocks ALL out-of-scope traffic" promise (project_view.cr) didn't hold
    # for Repeater. `interactive` waives only the up-front allowlist — the operator typed
    # this target — while Sandbox still hard-blocks each send (`Outbound#send_block`, which
    # mirrors `Interceptor#sandbox_blocks?`: EXCLUDE deliberately does NOT stop one
    # deliberate send; it only layers on for Fuzz/Miner's bigger blast radius).
    private def outbound : Gori::Outbound
      Gori::Outbound.interactive(@host.session.scope)
    end

    # `build_plan`, with a refusal on the status line instead of in the answer.
    private def repeater_plan(view : RepeaterView, requests : Array(Bytes), **options) : Repeater::Plan?
      plan = build_plan(view, requests, **options)
      return plan if plan.is_a?(Repeater::Plan)
      @host.status(plan.starts_with?("nothing to send") ? plan : "repeater: #{plan}")
      nil
    end

    # The assembled send for the current tab, or the refusal in the Repeater tab's own
    # vocabulary — the builder reports a machine-readable `Reason` and the sentence names the
    # TARGET pane's own format, where the CLI would name a flag and MCP a JSON field.
    #
    # `requests` is what the editor decided to put on the wire — already env-expanded and
    # length-synced by `RepeaterView`, whose hex / gRPC / decode / §…§ modes each own their
    # byte semantics — so the builder takes those bytes verbatim (`expand_request: false`)
    # rather than expanding a second time.
    # `literals` overrides the view's own literal set for a multi-tab plan (`build_send_group`).
    private def build_plan(view : RepeaterView, requests : Array(Bytes), *,
                           http2 : Bool = false, http3 : Bool = false, literals : Set(String)? = nil,
                           sse : Repeater::StreamBound? = nil,
                           slot_overlay : Bool = true,
                           list : Repeater::FieldList? = nil,
                           evidence : Bool = view.evidence?) : Repeater::Plan | String
      # `evidence:` is NOT the same knob as `expand_request: false`, which is why passing
      # only the latter left this tab substituting into a capture. `expand_request` says
      # "these bytes are already final"; the view had already run `Env.expand_wire` over
      # them, so the substitution had happened one layer up and the builder never saw a
      # `$KEY` to leave alone. `evidence:` is what tells the SENDER (session bindings) and
      # the unresolved-`$KEY` refusal that these bytes are a capture. See
      # `RepeaterView#evidence?` and `Repeater::Sender#evidence?`.
      # `evidence_literals` is the per-NAME half of that provenance, and only an evidence tab
      # has one to give: it is what lets the SEND seam resolve an operator's `$BIND.SESSION` /
      # `$GEN.RANDOM_HEX` in a ^R-from-History tab while leaving the capture's own `$filter`
      # literal — the rule `operator_env_vars` has always applied to the env-var pass one layer
      # up. Without it a seeded tab autocompleted `$GEN.RANDOM_HEX`, showed its format hint
      # under the caret, and put those bytes in the request line. See `Sender#evidence_literals`.
      Repeater::Plan.build(Repeater::PlanOptions.new(requests,
        expand_request: false, auto_content_length: false, evidence: evidence,
        evidence_literals: evidence ? (literals || view.evidence_send_literals) : nil,
        target: view.target, http2: http2 && !http3, http3: http3, sni: view.sni_override, ws_deflate: view.ws_deflate?,
        # This tab's own TLS fingerprint (#844) — the thing that makes two tabs against one
        # host with different values dial two different SSL contexts.
        tls_preset: view.tls_preset,
        verify: !@host.session.config.insecure_upstream?,
        # The session's LIVE instance, not a fresh `HostOverrides.load` — the proxy reads
        # this one and the Project tab's HOST OVERRIDES pane edits it under a Mutex, so a
        # copy taken here would miss every edit made after the tab opened (#367).
        overrides: @host.session.host_overrides, sse: sse, slot_overlay: slot_overlay,
        h2_fields: list.try(&.fields), h2_body: list.try(&.body)), outbound)
    rescue ex : Repeater::PlanError
      # The HTTP/3 refusal reuses UnsupportedScheme, whose sentence below would say the
      # opposite of the fix ("use http://"), so it is asked first.
      if why = ex.http3_refusal
        return Fmt.h3_refusal(why)
      end
      case ex.reason
      in Repeater::PlanError::Reason::NoRequest
        "nothing to send — the request is empty"
      in Repeater::PlanError::Reason::NoTarget, Repeater::PlanError::Reason::BadTarget
        "invalid target — use scheme://host[:port]/path"
      in Repeater::PlanError::Reason::UnsupportedScheme
        "unsupported scheme #{(ex.detail || "").inspect} — use http:// or https://"
      in Repeater::PlanError::Reason::UnresolvedEnv
        ex.mint_refusal.try { |note| "#{note} — add it in the Project tab's ENV pane" } ||
          Tui.unresolved_env_status(ex.detail)
      in Repeater::PlanError::Reason::TlsPreset
        # Unreachable from the TUI, where the value is only ever chosen by cycling the
        # known presets — but a tab restored from a project another version (or another
        # tool) wrote can carry any string, and this is the surface that has to say so.
        ex.message.to_s
      in Repeater::PlanError::Reason::Transform
        # Unreachable: the tab rewrites its draft with the palette verbs and never asks the
        # plan to (`RepeaterView#transform_request`). Worded for the day something does.
        ex.message.to_s
      end
    end

    # Persist the current repeater tab's edits (cheap no-op when clean). Sprinkled on
    # every path that leaves the editor — like Notes save-on-leave. False when the store
    # refused the write (and the refusal is already on the status line).
    def save_current_repeater : Bool
      return true unless tab = current_repeater_tab
      save_repeater_tab(tab)
    end

    # An earlier refused save may have left an inactive sub-tab dirty.
    def save_all : Bool
      @repeaters.map { |tab| save_repeater_tab(tab) }.all?
    end

    # Persist ONE session's request side. Parametrized rather than reading the active tab,
    # because a bulk `^R` sends several: `repeater_send` saves the tab it is about to put on
    # the wire, and `drain_results` later writes that tab's response onto the same row. With
    # a current-tab-only save the batch wrote four responses onto rows still holding their
    # PREVIOUS request bytes — a stored pair that never happened, and one every other surface
    # reads back as fact.
    #
    # A row someone else rewrote while this tab was being edited is not written over: see
    # `save_beside_peer`.
    #
    # A row that is not there, because its INSERT never committed or a peer deleted it under an
    # edit, is written again (`save_in_new_row`).
    def save_repeater_tab(tab : RepeaterTab) : Bool
      return save_in_new_row(tab) if tab.owes_row?
      return true unless (id = tab.db_id) && tab.view.dirty?
      v = tab.view
      return save_beside_peer(tab, id) if peer_ws_messages?(v, id)
      # Every column `update_repeater` writes, off the view: it writes them all unconditionally,
      # so one left out here clears what the row held (`ws_keep_key` on a request that is no
      # upgrade, #844's `tls_preset`). The RAW request text, NOT ws_upgrade_bytes (env-expanded):
      # baking the expanded form in would write secrets to the DB and defeat the reconcile guard.
      #
      # Checked before `clear_dirty`: a rolled-back UPDATE (a busy store, a peer holding the
      # writer) leaves the row on its PREVIOUS bytes, and marking the tab clean over that lets
      # the next reconcile poll paint the stale row back over the operator's edit.
      unless @host.session.store.update_repeater(id, v.target, v.request_text.to_slice, v.http2?, v.auto_content_length?,
               v.sni_override, ws_keep_key: v.ws_keep_key?, ws_http_only: v.ws_http_only?,
               tls_preset: v.tls_preset, http3: v.http3?, typed_over: v.typed_over_capture?, expected: tab.row)
        theirs = @host.session.store.get_repeater(id)
        return save_in_new_row(tab, DELETED_ELSEWHERE) unless theirs
        rewritten = tab.row.try(&.request_side) != theirs.request_side
        return save_beside_peer(tab, id) if rewritten && !holds_row?(v, theirs)
        unless rewritten # else the peer wrote what this tab holds
          @host.status(SAVE_REFUSED)
          return false
        end
      end
      tab.row = @host.session.store.get_repeater(id)
      return false unless save_ws_messages(v, id)
      v.clear_dirty
      true
    end

    DELETED_ELSEWHERE = "session deleted elsewhere — your edit is saved as a new one"

    # Give a tab no row holds a row of its own, with everything it shows. `notice` is for the
    # operator who had a saved tab: the id an agent or a script knew it by is gone.
    private def save_in_new_row(tab : RepeaterTab, notice : String? = nil) : Bool
      v = tab.view
      store = @host.session.store
      unless id = persist_new_repeater(v, tab.flow_id)
        @host.status(SAVE_REFUSED)
        return false
      end
      # Nothing stored says what the answer on screen was for. This tab does, when it sent it.
      digest = v.ws_mode? ? nil : v.sent_request.try { |sent| Evidence.request_digest(sent[1].to_slice) }
      persist_clone_extras(id, v, digest)
      store.set_repeater_tags(id, Repeater::Tags.serialize(v.tags)) unless v.tags.empty?
      tab.db_id = id
      tab.row = store.get_repeater(id)
      tab.owes_row = false
      store.set_repeater_positions(@repeaters.compact_map(&.db_id))
      v.frozen_count = 0 # any frozen copies went with the old row
      if notice
        @host.notifications.push(:warn, notice, goto: Jobs::Goto.new(:repeater, id))
        @host.status(notice)
      end
      return false unless save_ws_messages(v, id)
      v.clear_dirty
      true
    end

    SAVE_REFUSED = "request NOT saved (project busy) — leaving the tab dirty so the next save retries"

    # `ws_content?`, NOT `ws_mode?`: this asks whether there are frames to write, and a tab
    # sent as plain HTTP (`^V`) still HAS them. Asking the send-side question here meant
    # flipping a WS tab to HTTP and leaving the tab dropped every captured frame it held —
    # gori silently editing the operator's test case and reporting a successful save.
    #
    # Raw message lines — the store masks secrets; env tokens re-expand on send.
    # Checked, and BEFORE `ws_out_persisted`/`clear_dirty`: that write opens with
    # `DELETE FROM ws_messages`, so a rolled-back batch (a busy store, a live capture
    # holding the writer) leaves the session on its PREVIOUS frames. Marking the tab
    # clean over that loses the authored ones outright — this runs on every path that
    # LEAVES the editor, so there is no later save to retry from.
    private def save_ws_messages(view : RepeaterView, id : Int64) : Bool
      return true if persist_clone_frames(id, view)
      @host.status("ws frames NOT saved (project busy) — leaving the tab dirty so the next save retries")
      false
    end

    # Did someone else replace the frames of row `id` since this tab read them? They are rows of
    # their own, so `update_repeater`'s check does not see them. None at all is a tab whose first
    # frame write did not commit, not a peer's edit.
    private def peer_ws_messages?(view : RepeaterView, id : Int64) : Bool
      return false unless view.ws_content?
      theirs = stored_ws_messages(id)
      !theirs.empty? && theirs != view.ws_out_seed && theirs != view.ws_out_messages_raw
    end

    # Save a tab whose row an agent, `gori run` or a second gori rewrote while it was being edited
    # here: both versions stay. Theirs keeps the row, which is the one they know by id, and this
    # tab moves to a row of its own right after it. Notes answer the same conflict the same way.
    # Nothing to ask, so a send, a tab switch and quitting go on as they would have.
    #
    # The strip itself is not touched: a caller may hold indices into it. `reconcile` shows the
    # peer's version on the next poll.
    private def save_beside_peer(tab : RepeaterTab, theirs : Int64) : Bool
      v = tab.view
      store = @host.session.store
      unless id = persist_new_repeater(v, tab.flow_id)
        @host.status(SAVE_REFUSED)
        return false
      end
      v.name = SubtabClone.copy_name(v.name)
      persist_clone_extras(id, v, shown_answer_digest(v, theirs))
      store.set_repeater_tags(id, Repeater::Tags.serialize(v.tags)) unless v.tags.empty?
      tab.db_id = id
      tab.row = store.get_repeater(id)
      store.set_repeater_positions(@repeaters.compact_map(&.db_id).flat_map { |i| i == id ? [theirs, id] : [i] })
      v.frozen_count = 0 # those copies were frozen from the other row
      @host.notifications.push(:warn, KEPT_BOTH, goto: Jobs::Goto.new(:repeater, id))
      @host.status(KEPT_BOTH)
      return false unless save_ws_messages(v, id)
      v.clear_dirty
      true
    end

    KEPT_BOTH = "request changed elsewhere — yours is in a new tab"

    # What the answer on screen was sent for, when row `id` still holds that answer. The row's
    # digest belongs to a peer's answer once they have sent it too.
    private def shown_answer_digest(view : RepeaterView, id : Int64) : String?
      return unless (shown = view.sent_result) && (stored = @host.session.store.get_repeater_full(id))
      # Match stored_result's representation of a failure without a head.
      return unless (stored.response_head || Bytes.empty) == shown.head && stored.response_duration_us == shown.duration_us
      # An empty body is stored as NULL.
      return unless stored.response_error == shown.error && (stored.response_body || Bytes.empty) == (shown.body || Bytes.empty)
      return unless !!stored.response_incomplete == shown.incomplete?
      stored.response_request_sha256
    end

    # A tab a cross-session reload must NOT overwrite/remove: actively edited, mid
    # round-trip, or holding unsaved local edits.
    private def repeater_tab_locked?(tab : RepeaterTab) : Bool
      v = tab.view
      # A running minimize tracks its tab only by @minimize_job (not view.inflight?), so a
      # clean minimizing tab would otherwise be droppable/overwritable by a cross-session
      # reconcile — orphaning @minimize_job (phantom spinner + minimize blocked until restart).
      # Lock it until the terminal Report lands and clears @minimize_job.
      return true if (mj = @minimize_job) && mj[0].same?(v)
      # request_hex? too: a hex-edit session isn't necessarily dirty, and the peer apply
      # drops the open hex buffer (and with it the operator's place in it). Lock it.
      # `grpc_fields?` for the same reason as `request_hex?`: the FIELDS form is an editor
      # over the payload that the persisted request text cannot round-trip, so a reconcile
      # that restore()d under it would wipe an applied edit and put the caret nowhere.
      # `ws_connected?` too (#1630): a live session's socket and reader fiber are held only by
      # this tab's view, and `stop_all` / `close_live_ws` walk `@repeaters` to close them. A
      # cross-session reconcile that dropped a connected tab (a peer deleted its row) because it
      # was clean and not inflight would orphan the socket — it reads on, and nothing closes it.
      v.inflight? || v.dirty? || v.request_hex? || v.grpc_fields? || v.ws_connected? ||
        v.pane_insert?(:request) || v.pane_insert?(:target)
    end

    # Re-seed a ^R-from-History tab's captured-original diff baseline after a restore()
    # (reopen / cross-session sync). The source response lives in `flows`, re-fetched by
    # the persisted flow_id; no-op for a hand-authored (^N) tab or a deleted flow.
    private def seed_repeater_original(view : RepeaterView, flow_id : Int64?) : Nil
      return unless flow_id
      return unless detail = @host.session.store.get_flow(flow_id)
      view.seed_original(detail.response_head, detail.response_body)
      # The REQUEST half of the same row, which nothing read before: it is what lets a
      # reopened evidence tab tell its own `§` from the origin's instead of assuming the
      # worst about both. Every path that lands a tab undeclared — first open, a peer's
      # reconcile, a row appearing mid-session — comes through here right after, so this is
      # the one call site. See `RepeaterView#adopt_capture_markers`.
      view.adopt_capture_markers(detail.request_head, detail.request_body)
      view.adopt_capture_baselines(detail)
    end

    private def edit_repeater_request(ev : Termisu::Event::Key, view : RepeaterView) : Bool
      if view.request_hex?
        edit_repeater_request_hex(ev, view)
        return true
      end
      if view.grpc_fields?
        edit_repeater_grpc_fields(ev, view)
        return true
      end
      if view.chain_pane_active?
        view.handle_chain_pane_key(ev)
        return true
      end
      return handle_repeater_request_read(ev, view) unless view.request_insert?
      key = ev.key
      c = ev.char || key.to_char
      # ⇧arrow extends the INS selection, a plain arrow collapses it — `TextArea#move`
      # implements both, along with the ⌫/Del that removes the selection, replace-on-type,
      # and the wrap-aware band that paints it.
      #
      # ⇧↑ is deliberately NOT routed through the `at_top?` pop: at the top of the buffer a
      # plain ↑ leaves the editor for the target field above, and doing that mid-extend would
      # abandon a selection the operator is still building. Extending stays inside the editor,
      # where `move` clamps at line 0.
      # Everything below the pane-specific keys is `TextArea#handle_motion_key` — the ONE
      # definition of what the arrows, Page keys, ⇧selection and ⌥word chords do in a text
      # box, shared with Notes, Issues, Intercept, Decoder, JWT and the Fuzzer template. Only
      # the keys this pane answers differently are spelled out here:
      #
      #   * ⌫ / Del, because a marker delimiter raises a confirm first;
      #   * ↑ at the top of the buffer, because it leaves for the TARGET field above — but
      #     NOT while ⇧ is held: popping out mid-extend abandons a selection being built;
      #   * ⌥⌫, which is a motion in the shared set but has to pass the same marker guard,
      #     and is tested before plain ⌫ (a terminal may report it as Backspace+Alt).
      case
      when ev.ctrl_z?       then view.edit_undo
      when key.enter?       then view.edit_newline
      when word_delete?(ev) then edit_repeater_word_delete(view)
      when key.backspace?   then edit_repeater_delete(view, backward: true)
      when key.delete?      then edit_repeater_delete(view, backward: false)
      when key.up? && (view.at_top? && !ev.shift?)
        view.focus_first
      when view.edit_motion_key(ev) then nil
      else
        if c && !ev.ctrl? && !ev.alt?
          view.edit_insert(c)
          report_replaced(view.edit_last_replaced) # a printable over a selection REPLACES it
          view.set_preedit("")                     # commit preedit
        end
      end
      true
    end

    # ⌫ / Del in INS. A SELECTION outranks the marker-delimiter confirm, and the order is
    # not cosmetic: `marker_break_on_backspace` inspects the ONE character beside the caret,
    # so a caret parked just past a closing `§` raises "remove marker §N" for a marker the
    # selection need not even touch — and the confirm SKIPS the delete, so the selected text
    # survives while an unrelated marker is stripped on accept. Ask about the selection
    # first; the confirm still owns the no-selection case, which is the one it was written
    # for. (`pane_selection?` reports false while the request pane is in INS today, so this
    # is behaviour-identical until that view-side gate learns about the editor's own
    # selection — see the report; it is written this way so the order is already right when
    # it does.)
    private def edit_repeater_delete(view : RepeaterView, backward : Bool) : Nil
      unless view.pane_selection?
        span = backward ? view.marker_break_on_backspace : view.marker_break_on_delete
        return if guard_marker_delete(view, span)
      end
      backward ? view.edit_backspace : view.edit_delete
    end

    # ⌥⌫ / ⌃⌫ — delete the word behind the caret. The marker guard is asked exactly as a
    # single ⌫ asks it: a word delete can swallow a `§` delimiter just as easily, and it is
    # the same question ("this removes a marker — strip the whole thing?") over a wider span.
    private def edit_repeater_word_delete(view : RepeaterView) : Nil
      unless view.pane_selection?
        return if guard_marker_delete(view, view.marker_break_on_backspace)
      end
      view.edit_delete_word
    end

    # Every modified key the EDITOR owns rather than the keymap — see the `handle_body_key`
    # branch. Shared with the Fuzzer's controller in spirit, not in code: the two dispatchers
    # have different shapes, and one predicate each is cheaper than a mixin nobody else wants.

    # FIELDS-form keys for the REQUEST pane of a gRPC tab. Two modes in one handler because
    # they are two states of one widget: NAVIGATING the list (↑/↓, ↵ opens a value) and TYPING
    # a value (the field's own keys, ↵ applies, esc backs out to the list). `esc` at the list
    # level is the global one — `handle_key` leaves the form the same way it leaves hex.
    private def edit_repeater_grpc_fields(ev : Termisu::Event::Key, view : RepeaterView) : Nil
      key = ev.key
      if view.grpc_fields_editing?
        return if view.grpc_field_input_key(ev) # consumed by the value field
        if key.enter?
          if err = view.grpc_field_apply
            @host.status(err) # the text stays in the field so it can be corrected
          else
            # No `save_current_repeater`: a gRPC tab is session-only (the framed binary body
            # does not round-trip the text store), exactly as after a `^X` hex edit. `@dirty`
            # is what protects the tab from a cross-session reconcile.
            @host.status("field applied — the rest of the message is byte-for-byte as captured")
          end
        end
        # No `escape` arm: `handle_body_key`'s own escape chain intercepts it first and calls
        # `grpc_field_cancel` there, beside the hex and chain-pane exits. A second copy here
        # would never run and would be the one the next reader finds.
        return
      end
      # Space opens the space menu, exactly as it does in the request pane's READ mode. The
      # form's own hints name `␣Pf` and `␣Pr`, and swallowing space here made both of them
      # unpressable — a footer advertising a key that does nothing.
      return @host.open_space_menu if key.space? && !ev.ctrl? && !ev.alt?
      case
      when key.up?   then view.at_top? ? view.focus_first : view.grpc_field_move(-1)
      when key.down? then view.grpc_field_move(1)
      when key.enter?
        @host.status(view.grpc_field_begin || "type the value · ↵ applies · esc cancels")
      else
        # `i` opens the value field too — the same "i or ↵ enters INSERT" the text panes use.
        c = ev.char || key.to_char
        if c == 'i' && !ev.ctrl? && !ev.alt?
          @host.status(view.grpc_field_begin || "type the value · ↵ applies · esc cancels")
        end
      end
    end

    # Hex-edit keys for the REQUEST pane (overtype with 0-9a-f; Ins/Del/⌫ change length).
    private def edit_repeater_request_hex(ev : Termisu::Event::Key, view : RepeaterView) : Nil
      return view.focus_first if ev.key.up? && view.at_top? # ↑-at-top → target field above
      view.hex_key(ev)
    end

    private def edit_repeater_target(ev : Termisu::Event::Key, view : RepeaterView) : Bool
      if view.editing_sni?
        edit_repeater_sni(ev, view)
        return true
      end
      return handle_repeater_target_read(ev, view) unless view.target_insert?
      key = ev.key
      case
      when key.enter? then view.pane_advance(1)
      when key.up?    then view.exit_target_insert!; @host.request_focus(subtab_strip_shown? ? :subtabs : :menu)
      when key.down?  then view.pane_advance(1)
      else                 edit_target_common(ev, view)
      end
      true
    end

    # READ request: STRUCTURE stays local (caret motion, page, the pane ring); every COMMAND
    # letter defers to the keymap. `i`/`↵` (INSERT) and `x` (select line) used to be arms here
    # and are now `editor.insert` / `editor.insert-enter` in `Scope::Editor` and
    # `repeater.select-line` in `Scope::Repeater` — the chord `repeater.select-line` has
    # carried since read_edit.cr was written, and which this arm made dead (KEY_AUDIT §2d).
    private def handle_repeater_request_read(ev : Termisu::Event::Key, view : RepeaterView) : Bool
      return true.tap { @host.open_space_menu } if ev.key.space? && !ev.ctrl? && !ev.alt?
      key = ev.key
      c = ev.char || key.to_char
      selecting = ev.shift?
      # Only the VERTICAL arms ask about a held `⇧V`: at the pane's edge it must grow, not leave.
      # A sideways step or Home/End stays a plain caret move that collapses it, as in Notes.
      growing = selecting || editor_line_held?
      # ↵ on the MESSAGES pane of a live WebSocket session sends the cursor line on the open
      # socket (#1630), rather than entering INSERT. Only there: the handshake pane (:envelope)
      # and every non-live tab keep ↵ as edit.
      if key.enter? && view.req_pane == :decoded && view.ws_connected?
        repeater_ws_send_cursor
        return true
      end
      case
      when key.enter? then return false # editor.insert-enter
      when word_step?(ev)           then editor_word_move(key.left? ? -1 : 1, selecting)
      when key.up?, key.lower_k?    then view.at_top? && !growing ? view.focus_first : view.request_read_move(-1, 0, selecting: growing)
      when key.down?, key.lower_j?  then view.request_read_move(1, 0, selecting: growing)
      when key.left?, key.lower_h?  then view.request_read_move(0, -1, selecting: selecting)
      when key.right?, key.lower_l? then view.request_read_move(0, 1, selecting: selecting)
      when key.page_up?             then view.request_read_page(-1, selecting: selecting)
      when key.page_down?           then view.request_read_page(1, selecting: selecting)
      when key.home?, key.end?      then view.request_read_motion_key(ev) # ⌃/⌥ jump the buffer
      when c && !ev.ctrl? && !ev.alt? && !c.control?
        return false # i INSERT, x select-line, y copy, Global c/i/s, …
      end
      true
    end

    # ^Z / ^⇧Z with the REQUEST pane focused. The pane can hold more than the text: the hex
    # buffer, an open gRPC value and the marker CHAIN keep their own history. The text's redo is
    # the keymap's (`editor.redo`).
    private def request_history_key(ev : Termisu::Event::Key, view : RepeaterView, step : Symbol) : Bool
      return true unless view.pane_drawn?(:request) # never undo an editor that is off screen (#1421)
      if view.request_hex?
        view.hex_key(ev)
      elsif view.grpc_fields?
        view.grpc_field_input_key(ev)
      elsif view.chain_pane_active?
        view.handle_chain_pane_key(ev)
      elsif step == :redo
        return false
      else
        view.edit_undo
      end
      true
    end

    private def handle_repeater_target_read(ev : Termisu::Event::Key, view : RepeaterView) : Bool
      return true.tap { @host.open_space_menu } if ev.key.space? && !ev.ctrl? && !ev.alt?
      key = ev.key
      c = ev.char || key.to_char
      selecting = ev.shift?
      case
      when key.enter? then return false # editor.insert-enter
      when key.up?, key.lower_k?    then @host.request_focus(subtab_strip_shown? ? :subtabs : :menu)
      when key.down?, key.lower_j?  then view.pane_advance(1)
      when key.left?, key.lower_h?  then view.target_read_move(-1, selecting: selecting)
      when key.right?, key.lower_l? then view.target_read_move(1, selecting: selecting)
      when key.home?                then view.target_home(selecting)
      when key.end?                 then view.target_end(selecting)
      when c && !ev.ctrl? && !ev.alt? && !c.control?
        return false # i INSERT, x select-line, y copy, Global c/i/s, …
      end
      true
    end

    # The SNI override sub-field: same single-line editing (the view's target mutators
    # self-route to it while editing_sni?), but ↵/↑ return to the URL row rather than
    # advancing panes, and ↓ still drops into the Request pane below.
    private def edit_repeater_sni(ev : Termisu::Event::Key, view : RepeaterView) : Nil
      key = ev.key
      case
      when key.enter?, key.up? then view.exit_sni_field
      when key.down?           then view.pane_advance(1)
      else                          edit_target_common(ev, view)
      end
    end

    # Shared single-line editing for the TARGET / SNI fields (both route through the view's
    # target_* mutators): the `LineEdit` keys (^A/^E/^U/^W, word motion, Home/End/Delete),
    # ←/→, backspace, and literal insert.
    private def edit_target_common(ev : Termisu::Event::Key, view : RepeaterView) : Nil
      key = ev.key
      case
      when act = LineEdit.action(ev) then view.target_line_edit(act)
      when key.backspace?            then view.target_backspace
      when key.left?                 then view.target_move(-1)
      when key.right?                then view.target_move(1)
      else
        if c = LineEdit.typed_char(ev)
          view.target_insert(c)
          view.set_preedit("")
        end
      end
    end

    # Response/Diff pane: STRUCTURE stays here, every bare letter defers to the keymap
    # (rebindable verbs + Global breath). `x` is `repeater.select-line` and `↵` is
    # `repeater.send-enter`, both in `Scope::Repeater` — this pane is read-only, so
    # `Scope::Editor` is NOT in the chain here and `↵` cannot collide with the request
    # pane's INSERT. The bare `b` that shadowed the global `^B` reveal in this one pane is
    # gone (KEY_AUDIT §2e).
    private def handle_repeater_response(ev : Termisu::Event::Key, view : RepeaterView) : Bool
      return true.tap { @host.open_space_menu } if ev.key.space? && !ev.ctrl? && !ev.alt?
      key = ev.key
      selecting = ev.shift?
      transcript = view.ws_mode? || view.grpc_mode?
      nav = view.resp_navigable?
      c = ev.char || key.to_char
      # ←/→ (and ⇧←/⇧→) move the read caret by a character in EVERY navigable response shape,
      # transcripts included. They used to be gated off for WS / gRPC, which left the
      # transcript with vertical motion only — while a mouse drag across the same rows selected
      # by character and `resp_copy_text` copied exactly that char span. Nothing in the model
      # was transcript-specific: `resp_drawn_source` reports a decoration offset of 0 for a
      # transcript (only DIFF has one), so the caret columns are the row's own columns.
      case
      when key.enter? then return false # repeater.send-enter
      when key.up?, key.lower_k?    then view.at_top? ? view.focus_first : resp_nav_step(view, -1, 0, selecting, nav)
      when key.down?, key.lower_j?  then resp_nav_step(view, 1, 0, selecting, nav)
      when key.left?, key.lower_h?  then resp_nav_step(view, 0, -1, selecting, nav)
      when key.right?, key.lower_l? then resp_nav_step(view, 0, 1, selecting, nav)
        # Page/line-edge keys, ⇧ extending — the set every other read pane in the tree has
        # (`ReadPane#motion_key`, `HistoryView#detail_line_edge`/`#detail_page_rows`, and the
        # request editor beside this one). They sat in NO arm before, so the trailing `true`
        # swallowed all four and they moved nothing.
        #
        # ABOVE the `transcript` arm on purpose: a WS/gRPC/group transcript is navigable text
        # with a caret, exactly like a plain response — the same reasoning the ←/→ comment
        # above gives. Only the d/x/p TOOLS are transcript-less.
        #
        # A page step goes through `resp_move`, so on a split column it crosses cards only
        # when the caret is ALREADY on the boundary line — the same condition a single ↓ has
        # to meet. From mid-card it pages within the card.
      when key.page_up?   then resp_nav_step(view, -view.resp_page_rows, 0, selecting, nav)
      when key.page_down? then resp_nav_step(view, view.resp_page_rows, 0, selecting, nav)
        # Home/End return FALSE on a hex dump (no lines to have edges) so the shell's
        # ±JUMP_ROWS reaches `body_scroll` and jumps the dump to top/bottom — History's hex
        # fallthrough. The MODIFIED form never arrives here at all: `handle_body_key` hands it
        # to `response_buffer_motion` on text and defers it to the keymap on a hex dump.
      when key.home? then return view.resp_line_edge(-1, selecting: selecting)
      when key.end?  then return view.resp_line_edge(1, selecting: selecting)
      when transcript
        # Transcript: no d/p tools; still let Global breath / copy / select-line through.
        return false if c && !ev.ctrl? && !ev.alt? && !c.control?
      when c && !ev.ctrl? && !ev.alt? && !c.control?
        return false # x select-line, d diff, p pretty, y copy, Global c/i/s, …
      end
      true
    end

    private def resp_nav_step(view : RepeaterView, dr : Int32, dc : Int32, selecting : Bool, nav : Bool) : Nil
      nav ? view.resp_move(dr, dc, selecting: selecting) : view.scroll(dr)
    end
  end
end
