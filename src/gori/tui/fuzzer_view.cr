require "json"
require "./screen"
require "./theme"
require "./frame"
require "./input_mode"
require "./text_read_state"
require "./line_field_read"
require "./read_cursor"
require "./read_pane"
require "./gutter"
require "./traffic_empty_state"
require "./text_area"
require "./fmt"
require "./spark"
require "./chain_pane"
require "./chain_overlay"
require "./viewport"
require "../store"
require "../fuzz"
require "../entity"
require "../proxy/codec/body"
require "../proxy/h2/grpc"
require "../decoder"
require "./fuzz_set_overlay"
require "./fuzz_advanced_overlay"
require "../repeater/flow_request"
require "../env"
require "./highlight"
require "./repeater_view/target_field"
require "../saml"
require "../jwt"
require "../graphql"
require "../form_data"
require "./subtab_clone"
require "./fuzzer_result_window"
require "./subtab_marks"
require "../hotkeys"
require "../plural"

module Gori::Tui
  # One Fuzzer/Intruder session (a sub-tab under the Fuzzer tab). Holds the editable
  # target + §-marked template + the run config (mode / payload sets / matchers /
  # engine opts) + the streamed results. Panes (focus ring): target ▸ template ▸
  # config ▸ results; `:detail` swaps over the results pane when a row is opened.
  #
  # Config is edited in-pane with a small command line (no modal overlay): type e.g.
  # `mode clusterbomb`, `list a,b,c`, `match status:200,500`, `concurrency 50`.
  class FuzzerView
    include SubtabRef # a sub-tab strip may hold a mark on this view (#683)
    # The TARGET card's URL + TLS SNI fields, exactly as RepeaterView's: an https vhost sweep
    # seeded from History (⇧I) needs an SNI, and `@sni` is persisted, restored, reconciled,
    # cloned and handed to `build_engine` like the Repeater's.
    include TargetField
    include ChainPaneHost # commit / discard / key routing on the CHAIN pane, shared with Repeater
    @registry : Verb::Registry? = nil
    enum ResultIoState
      Idle
      Spooling
      Ready
      Saving
      Loading
      Saved
      Failed
    end

    # Aggregated result distribution for the DIST sidebar. Raw numbers only — bakes no
    # Color, so a theme switch needs no cache rebuild (colours resolve live at draw).
    record DistData,
      codes : Array({Int32, Int32}), # (status, count), ascending
      err : Int32,                   # status-nil rows (network/timeout failures)
      len_hist : Array(Int32), len_min : Int64, len_max : Int64,
      words_hist : Array(Int32), words_min : Int32, words_max : Int32,
      time_hist : Array(Int32), time_min : Int64, time_max : Int64

    @results : Deque(Fuzz::Result)

    # One line of the GROUPED results list (#1351): a cluster's header — its representative
    # row — or one of its members when the cluster is expanded. Parallel to `sorted_results`.
    # `in_window` is how many of the cluster's members the display window still holds.
    record GroupLine, cluster : Fuzz::Clusters::Cluster, header : Bool, in_window : Int32 = 0

    STATUS_MAX_ROWS =  6 # ≤ this many distinct codes → per-code bars; else collapse to classes
    DIST_MIN_TOTAL  = 60 # narrowest bottom width that still earns a sidebar
    DIST_MIN_VW     = 22 # min / max sidebar width
    DIST_MAX_VW     = 34
    # Results-table payload column, in display COLUMNS (see `payload_cell`). The header
    # string in `render_results` reserves exactly this much between `#` and `status`.
    PAYLOAD_COL_W = 22
    # The `time` cell's width once extractor columns follow it, so they line up under their header.
    TIME_COL_W = 7

    getter focus : Symbol # :target | :template | :config | :results | :detail
    getter target : String
    getter? http2 : Bool
    # HTTP/3 (#825), never true beside `@http2`: each toggle turns the other off.
    getter? http3 : Bool
    getter? loaded : Bool
    getter? dirty : Bool
    getter? running : Bool
    # PROVENANCE: this template's bytes came out of a CAPTURED FLOW (⇧I from History /
    # Sitemap / Issues evidence), not a request the operator drafted here. Feeds
    # `Fuzz::PlanOptions#evidence?` — see `evidence_template` for what it turns off and
    # why an operator edit does NOT clear it.
    getter? evidence : Bool
    property name : String?
    property job_id : Int32 # bottom-bar/notification job handle (0 = no active job)
    getter config : Fuzz::Config
    getter matcher : Fuzz::Matcher
    # The named extractors (#1592), in column order — History's column model, so the History
    # `ColumnsOverlay` / `ColumnOverlay` pair edits them. Staged here and handed to the matcher
    # only when the next run is built (`extractors`), so an edit never reaches a run in flight.
    getter extractor_columns = [] of Store::DisplayColumn
    # The list the current or reopened run extracted with, which a save records.
    @run_extractors = [] of Fuzz::Extractor
    # The match rule the rows in RESULTS were judged by (`rule_mark`), nil before any run.
    @run_rules : Array(String?)? = nil
    getter run_keep : Fuzz::Keep
    # The index of the result this run's `stop_on` tripped on (issue #1270): the live run's
    # `DoneEvent#stop_index`, or a reopened run's `fuzz_runs.stop_idx`, so both mark the same
    # row. Nil unless the run ended `condition_met`.
    getter run_stop_idx : Int64?

    def extractor_columns=(cols : Array(Store::DisplayColumn)) : Nil
      @extractor_columns = cols.map_with_index do |c, i|
        Store::DisplayColumn.new(0_i64, i, c.label, Gori::MessageSide::Response, c.kind,
          c.selector, c.pos_start, c.pos_end, c.width)
      end
      @dirty = true
    end

    # The staged list as the matcher takes it.
    def extractors : Array(Fuzz::Extractor)
      @extractor_columns.map { |c| Fuzz::Extractor.new(c.label, c.token_loc) }
    end

    # Move extractor `i` one slot along `dir`; false off either end.
    def move_extractor(i : Int32, dir : Int32) : Bool
      j = i + dir
      return false unless 0 <= i < @extractor_columns.size && 0 <= j < @extractor_columns.size
      self.extractor_columns = @extractor_columns.dup.tap(&.swap(i, j))
      true
    end

    def delete_extractor(i : Int32) : Bool
      return false unless 0 <= i < @extractor_columns.size
      self.extractor_columns = @extractor_columns.dup.tap(&.delete_at(i))
      true
    end

    def set_registry(registry : Verb::Registry) : Nil
      @registry = registry
    end

    # The RESULTS sort chip's key. `fuzz.sort` has no chord by default (bare `o` is unbound,
    # it is a menu row), so the chip names the menu route unless the operator bound one.
    private def sort_key_label : String
      Shortcut.badge(@registry, "fuzz.sort", Hotkeys::CHIP_FALLBACK)
    end

    PANE_ORDER = [:target, :template, :config, :results]

    def initialize(@result_window : FuzzerResultWindow = FuzzerResultWindow.new)
      @name = nil
      @target = ""
      @tcx = 0
      @sni = ""
      @scx = 0             # caret in the SNI row (@tcx is the URL row's)
      @target_field = :url # which field the TARGET pane edits: :url | :sni
      @http2 = false
      @http3 = false
      @session_options = nil.as(Fuzz::SessionOptions?)
      @session_options_error = nil.as(String?)
      @session_options_raw = nil.as(String?)
      # `Fuzz::SessionConfig#unread`: stored values this view could not apply, kept for the
      # re-save and refused at run; a key goes once the operator sets that knob again.
      @session_unread = {} of String => JSON::Any
      @evidence_override = nil.as(Bool?)
      @evidence = false
      # The `$NAME`s the SEEDED template arrived with — see `operator_env_vars`, and
      # `RepeaterView#adopt_evidence_env_seed` for the model. Empty on a draft, where every `$`
      # is the operator's by definition.
      @evidence_env_names = Set(String).new
      # The bytes that set was derived from, and the grammar revision it was derived under.
      @evidence_env_seed = ""
      @evidence_env_rev = Env.highlight_rev
      # Whether a `$BIND`/`$GEN` typed over the capture resolves: it did in the Repeater tab the
      # request came from. A ⇧I template goes out as it was captured.
      @typed_binds = false
      @editor = TextArea.new
      @editor.gutter = true
      # Soft wrap, Burp-style, exactly as the Repeater's request pane: a long header, URL or
      # §-marked minified body spills onto continuation rows and the line number stays on the
      # first of them. Replaces the `follow_x` horizontal scroll this pane used to carry — a
      # request you have to pan sideways to read is a request you misread, and here the thing
      # off the right edge is a `§…§` marker whose position IS the payload's insertion point.
      @editor.wrap = true
      @editor.env_complete = true # `$KEY` autocomplete against the registered env vars (expanded on send)
      @editor.chain_peek = true   # tooltip revealing the concealed ¦chain of the §…§ marker under the caret
      @last_synced_config = ""    # last store config blob applied (reconcile equality)
      @config = Fuzz::Config.new(keep_bodies: :all)
      @sets = [] of SetSpec
      @matcher = Fuzz::Matcher.new(keep_bodies: :all)
      # CONFIG pane state — a calm, single-axis summary (no text field, no caret). @cfg_row
      # is the row cursor (↑/↓) over the payload-set rows + Add + Mode + Advanced + Run;
      # all text entry lives in the Set / Advanced overlays. @cfg_scroll windows the sets.
      @cfg_row = 0
      @cfg_scroll = 0
      @s_conc = "20" # engine numeric fields are edited (in the Advanced overlay) as string
      @s_rate = ""   # buffers, committed to @config at build/persist time (so a field can be cleared)
      @s_timeout = ""
      @s_retries = "0"
      @s_max_req = ""
      # Schema-known gRPC field positions, as a comma-separated list of specs (the ADVANCED
      # card's "gRPC field(s)" row → `Fuzz::PlanOptions#grpc_fields`). Blank = none, which is
      # every sweep that came before. A view buffer rather than a `Fuzz::Config` knob because
      # it declares POSITIONS, not run behaviour — the same side of that line `marks` is on.
      @s_grpc_fields = ""
      @s_m_regex = "" # regex fields buffered as source strings, compiled on commit
      @s_f_regex = ""
      # `stop_on` (issue #1240): `@s_stop_after` ends the run once the matchers hit N times
      # (blank = never), `@s_stop_on` is one DIM:SPEC condition term (blank = none, compiled to
      # `Matcher#stop_condition` by `commit_buffers`, its grammar errors surfaced by
      # `stop_on_error`). Buffers like the numeric/regex ones, for the same "a field can be
      # cleared mid-edit" reason.
      @s_stop_after = ""
      @s_stop_on = ""
      # The request-time macro (#1350), as typed in the ADVANCED card. Buffers, not a `Spec`, for
      # the reason the ones above are: a half-typed cadence must not break the overlay, and what
      # the operator typed is what the card shows again. `commit_buffers` builds the spec
      # (`Fuzz::Config#request_macro`); `macro_error` names a value that does not read.
      @s_macro_steps = ""
      @s_macro_every = ""
      @s_macro_expect = ""
      @s_macro_on_failure = ""
      # Memoized "Run · N requests" count, recomputed only when the config signature
      # (mode + sets + marker count) changes, so the summary row never rebuilds sources each frame.
      @run_count_cache = nil.as(Int64?)
      @run_count_sig = nil.as({Fuzz::Mode, Int32, String}?)
      @run_count_sets = [] of SetSpec
      @results = @result_window.rows
      @results_rev = 0_i64 # bumped on every @results mutation — the DIST cache key
      @run_result_count = 0_i64
      @run_matched_count = 0_i64
      @run_error_count = 0_i64
      @run_failed_count = 0_i64 # rows that failed: `error_count` also counts retry attempts
      # The template snapshot the CURRENT run's results were generated from — the RESULT
      # detail must reconstruct each request against this, not the live @editor buffer,
      # which the user may have edited (adding/removing §…§ markers) since the run.
      @run_template = nil.as(Fuzz::Template?)
      @pending_template = nil.as(Fuzz::Template?)
      # {update_content_length?, add_cl_when_missing (always true), keep_bodies} as of the run
      # that produced @results — frozen alongside @run_template for the same reason: the
      # reconstruction and the note that names the retention policy must describe THAT run,
      # not whatever the CONFIG pane says now.
      @run_policy = nil.as({Bool, Bool, Symbol}?)
      @pending_policy = nil.as({Bool, Bool, Symbol}?)
      # The query/form positions THAT run percent-encoded for, frozen for the same reason
      # again: `result_request` re-renders a row whose request the retention policy did not
      # keep, and a reconstruction that skipped the encode would show `<script>` in a query
      # string that carried `%3Cscript%3E` — the row's payload column already shows the raw
      # payload, so the pane would be quietly claiming the wire looked like that too.
      @run_auto_encode = nil.as(Fuzz::AutoEncode?)
      @pending_auto_encode = nil.as(Fuzz::AutoEncode?)
      # …and whether THAT run recomputed the gRPC 5-byte length prefix
      # (`Generator#reframe_grpc?` — the toggle AND a template the reframe can repair). Same
      # argument once more, aimed at the OTHER length declaration a request carries: with the
      # toggle on, the wire got a recomputed prefix and a reconstruction that skipped the pass
      # showed the stale one — which for a gRPC sweep is exactly the byte under test.
      @run_reframe_grpc = false
      @pending_reframe_grpc = false
      # …and the gRPC field positions it swept, frozen for the same reason as everything above:
      # `result_request` reconstructs a row whose bytes were not retained, and a field position's
      # payload lives INSIDE a re-encoded protobuf message, not in a `§…§` span of the template.
      # Without it the reconstruction hands the base `Template` a payload vector longer than its
      # position list, which `render_spans` appends past the last segment — the capture with the
      # payload dangling off the end of the frame, under a Content-Length resynced to cover it.
      @run_grpc_fields = nil.as(Fuzz::GrpcFieldTemplate?)
      @pending_grpc_fields = nil.as(Fuzz::GrpcFieldTemplate?)
      @pending_websocket = false
      # …and the labels the run is counted, saved and judged under, off the PLAN's own copy
      # (see `RunLabels`). nil until a build, and spent by the `begin_run` that reads it.
      @pending_labels = nil.as(RunLabels?)
      # `Fuzz::Plan#rewrites_content_length?` as of the last plan build, plus the
      # `@editor.edits` revision it was computed at — an edit to the template invalidates
      # the answer, and a stale "your CL is being rewritten" is worse than none.
      @cl_rewrite = false
      @cl_rewrite_rev = -1
      # …and `Fuzz::Plan#unframed_body?`, revision-scoped for the same reason: it is a claim
      # about THIS template buffer, and an edit that adds a Content-Length must retract it.
      @unframed_body = false
      @unframed_body_rev = -1
      @chunked_note = nil.as(String?)
      @unused_sets = 0
      @payload_reports = [] of Gori::PayloadFrom::Report
      @macro_info = nil.as(Gori::RequestMacro::Info?)
      @sel = 0
      @scroll = 0
      @results_last_h = 0 # result rows the last frame drew — the PgUp/PgDn step
      @sort = :index
      @matched_only = false
      # Group RESULTS by response shape (#1351): one representative row per cluster, folded
      # by default and expanded with →. `@clusters` counts the WHOLE run — every appended
      # result, or every stored row of a reopened run — while the members a cluster expands to
      # are the rows still in the display window. The order is `o`'s value while grouped.
      @grouped = false
      @group_order = Fuzz::Clusters::Order::Rare
      @expanded = Set(Int64).new
      @expanded_rev = 0
      @clusters = Fuzz::Clusters.new
      @group_lines = [] of GroupLine
      # Header rows drawn from a cluster's metrics-only representative (no member left in the
      # window), by result index — see `outside_window?`.
      @outside_reps = Set(Int64).new
      @opened = nil.as(OpenedRow?)
      # §-region offsets, recomputed only when the buffer changes (keyed on @editor.edits).
      # Backs BOTH the template tint colours and the Sets→marker chips, so they can't disagree.
      @prepared_count_key = ""
      @prepared_count = 0
      @marker_text_rev = -1
      @marker_spans = [] of {Int32, Int32}
      @marker_regions_rev = -1
      @marker_regions_cache = [] of {Int32, Int32, Int32}
      # The chain under the cursor, cached on {editor revision, cursor} — render_chain_pane
      # reads it every frame the pane is visible, so a stationary cursor mustn't re-join +
      # re-scan the whole template buffer each frame (mirrors marker_spans).
      @chain_rev = -1
      @chain_cursor = -1
      @chain_cache = nil.as(String?)
      # The CHAIN sub-pane: a visible editor for the Decoder chain of the §…§ marker under
      # the TEMPLATE cursor (transform applied to each payload on send). @chain_focused =
      # editing it; @chain_marker_cursor remembers which marker to commit back to.
      @chain_pane = ChainPane.new
      @chain_focused = false
      @chain_marker_cursor = 0
      @show_dist = true            # the DIST sidebar beside RESULTS (toggled with `v`)
      @link_host_to_target = false # armed by `load_blank`; see `sync_host_to_target_once`
      @dist_cache = nil.as(DistData?)
      @dist_cache_rev = -1_i64
      @dist_cache_w = -1
      # Reused scratch for build_dist's histogram inputs — cleared + refilled each rebuild so a
      # live run doesn't reallocate three growing arrays every frame. Not stored in DistData
      # (histogram consumes them into fresh bin arrays), so clearing on the next rebuild is safe.
      @dist_lens = [] of Int64
      @dist_words = [] of Int32
      @dist_times = [] of Int64
      # Results-pane memos, all keyed on @results_rev (the O(n)/O(n log n) scans below
      # ran EVERY frame — the busiest moment is a live run streaming results, each of
      # which forces a redraw). matched_count is rev-only; the sorted view also keys on
      # the sort order + matched-only toggle.
      #
      # NOTE on matched_count: during a live run @results_rev bumps per appended result, so
      # this key never hits and the count(&.matched?) scan does run every frame. Maintaining
      # the count incrementally instead was tried and benched at 5,000 rows
      # (bench/fuzz_view_frame_bench.cr) — no measurable difference, the frame is dominated by
      # cell drawing. Left as a memo rather than trade a self-correcting recompute for state
      # that several mutation sites must keep in sync for no gain.
      @matched_count_cache = 0
      @matched_count_rev = -1_i64
      @sorted_cache = nil.as(Array(Fuzz::Result)?)
      @sorted_cache_rev = -1_i64
      @sorted_cache_sort = :index
      @sorted_cache_matched = false
      @sorted_cache_group = nil.as({Fuzz::Clusters::Order, Int32}?)
      @sorted_cache_at = Time.instant # see SORT_REFRESH
      @progress = nil.as(Fuzz::Progress?)
      @run_total = nil.as(Int64?)
      @run_started_at = 0_i64
      @run_clock_from = Time.instant # the same moment, monotonic
      @run_status = ""
      @run_target = ""
      @run_http2 = false
      @run_http3 = false
      @run_sni = nil.as(String?)
      @run_mode = ""
      # The size of the groups the run in RESULTS went out in (`Fuzz.group_size` of its label);
      # nil for a run that was not a grouped sweep.
      @run_group_size = nil.as(Int32?)
      @run_tls_preset = nil.as(String?)
      @run_websocket = false
      @run_verbatim = false
      @run_max_requests = nil.as(Int64?)
      # The archive policy this run's spool/Shift-E was frozen under (issue #1240) — captured at
      # `begin_run` like the other `@run_*` snapshot fields, so a post-run config edit does not
      # change what the saved run records.
      @run_keep = Fuzz::Keep::All
      @run_stop_idx = nil.as(Int64?)
      # What the running run's TARGET / TEMPLATE / sets / Mode were at `begin_run` — see
      # `edited_since_run_start?`. `@next_run_noticed` keeps its toast to once per run.
      @run_edit_mark = nil.as(EditMark?)
      @next_run_noticed = false
      @saved_run_id = nil.as(Int64?)
      @failed_save_run_id = nil.as(Int64?)
      @result_io_state = ResultIoState::Idle
      @load_return_state = ResultIoState::Idle
      @loaded_saved_run = false
      @run_generation = 0_i64
      @filed_flows = {} of Int64 => Int64
      @job_id = 0
      @stop_requested = false
      @detail_pane = :response
      # The RESULT detail's caret, selection, scroll anchor and whole draw. This pane is one of
      # the three hand-rolled copies `ReadPane` was extracted to replace (see its class comment)
      # and the last to move onto it: it carried its own `@detail_scroll` / `@detail_xscroll` /
      # `@detail_last_h` / `ReadCursor` plus its own `ensure_detail_visible`, and the drift
      # between that copy and the Decoder's was already a documented bug.
      #
      # Gutter on: these rows ARE lines of the request/response under test. Wrap on: a fuzz
      # response is attacker-shaped, so "one enormous line" is the normal case here, and the
      # tail of it used to be reachable only by panning sideways with ⇧←/→.
      @detail_read = ReadPane.new(gutter: true, wrap: true)
      @target_mode = InputMode::Read
      @template_mode = InputMode::Read
      @template_read = TextReadState.new
      @target_read = LineFieldRead.new
      # Decoded-protocol panes for the OPEN result detail (SAML/JWT/GraphQL/form),
      # parsed once per opened row (@decoded_index guards re-decode). Each nil/empty
      # one means that pane isn't offered — mirrors the History detail decode strip.
      @d_saml = nil.as(Saml::Doc?)
      @d_jwts = [] of Jwt::Found
      @d_graphql = nil.as(Graphql::Op?)
      @d_form = nil.as(Array(FormData::Field)?)
      @decoded_index = nil.as(Int64?)
      # The reconstructed request / decoded response text of the OPEN result detail,
      # cached by {pane, row index} — the request pane re-parsed the template + rendered
      # payloads and the response pane re-scrubbed + split the whole (possibly multi-MiB)
      # body on EVERY scroll keystroke. The selected row is fixed while the detail is open
      # (same invariant @decoded_index relies on), so this only recomputes on pane/row change.
      @detail_lines_cache = nil.as(Array(String)?)
      @detail_lines_key = nil.as({Symbol, Int64, Bool}?)
      @detail_note_count = 0
      # The Array `@detail_read` is currently pointed at, compared by IDENTITY — see
      # `sync_detail_source`.
      @detail_source_lines = nil.as(Array(String)?)
      # Styled overlay for the detail lines (syntax highlighting), keyed by pane/row +
      # theme revision so a palette switch rebuilds it. Held in lockstep with the plain
      # @detail_lines_cache; the plain lines still back the gutter/cursor/selection math.
      @detail_styled_cache = nil.as({Array(Highlight::Line), Highlight::Windowed}?)
      @detail_styled_key = nil.as({Symbol, Int64, Bool}?)
      @detail_styled_rev = 0_u32
      @focus = :template
      @loaded = false
      @dirty = false
      @running = false
    end

    # --- loading -------------------------------------------------------------
    # ⇧I: a CAPTURED flow becomes this session's template. `evidence` is set here and
    # nowhere else, because this is the only loader whose bytes came off the wire.
    #
    # Which is exactly why the bytes get two things done to them here and nowhere else:
    #
    #   * every `§` is escaped to the `§§` literal `Fuzz::Template.parse` already defines.
    #     `§…§` is this pane's INJECTION-POSITION syntax, but `§` is also U+00A7, ordinary
    #     text a German or legal body carries constantly — so a captured `"mk":"§SEED§"`
    #     used to arrive as a live position the operator never marked, and a run replaced
    #     the site's own text with every payload in the set. Escaping keeps the bytes:
    #     `render` puts the single `§` back on the wire, the Content-Length still agrees,
    #     and ^K still marks whatever the operator actually points at. (RepeaterView's
    #     `space ▸ F` seed applies the same escape at the same kind of seam.)
    #   * no `.scrub`. A capture is EVIDENCE and may legitimately not be valid UTF-8 — a
    #     protobuf/gRPC frame, a gzip'd POST, a latin-1 form field. Scrubbing rewrote each
    #     such byte to the three bytes of U+FFFD before the operator ever saw the request,
    #     and `Plan.build` then resynced Content-Length to the corruption. `Template.parse`
    #     / `render` and `evidence_template` are all byte-oriented, and RepeaterView#load
    #     never scrubbed; this was the one loader that did.
    def load(detail : Store::FlowDetail) : Nil
      built = Repeater::FlowRequest.build(detail)
      @http2 = built.http2
      @http3 = built.http3
      @target = built.target
      @tcx = @target.size
      # The capture's SNI when it is not just the host (`FlowRequest.seed_sni`): a sweep of a
      # fronted / vhost-routed flow has to present the name the client did.
      @sni = Repeater::FlowRequest.seed_sni(detail) || ""
      @scx = @sni.size
      @target_field = :url
      @editor.set_text(String.new(Fuzz::Template.escape_literal_markers(built.bytes)))
      @evidence = true
      @typed_binds = false
      seed_env_baseline
      @focus = :template
      @loaded = true
      @dirty = false
    end

    # `captured` is the text whose `$NAME`s a Repeater tab holds as captured data
    # (`RepeaterView#captured_seed`): they stay literal here too, and any other name resolves.
    def load_request(target : String, request_text : String, http2 : Bool, sni : String,
                     http3 : Bool = false, evidence : Bool = false, captured : String? = nil) : Nil
      @target = target
      @tcx = target.size
      @http2 = http2 && !http3
      @http3 = http3
      @sni = sni
      @scx = @sni.size
      @target_field = :url
      @link_host_to_target = false
      # A hand-written Repeater seed and ^N are DRAFTS: the operator authored those bytes, so a
      # `$KEY` in them is a variable reference they meant. `evidence` is a request gori has
      # already sent off a capture, seeded as `load` seeds the capture.
      request_text = String.new(Fuzz::Template.escape_literal_markers(request_text.to_slice)) if evidence
      @editor.set_text(request_text)
      @evidence = evidence || !captured.nil?
      @typed_binds = !captured.nil?
      seed_env_baseline(captured || @editor.wire_text)
      @focus = :template
      @loaded = true
      @dirty = false
    end

    # A fresh, hand-authored fuzz session (^N). Focus starts on the TARGET field —
    # the scaffold URL is a placeholder you almost always change first (mirrors
    # RepeaterView#load_blank; the ⇧I/from-Repeater paths keep template focus since their
    # URL is already real).
    def load_blank : Nil
      load_request(BLANK_TARGET, "GET / HTTP/1.1\r\n#{BLANK_HOST_LINE}\r\n\r\n", false, "")
      @focus = :target
      @link_host_to_target = true
    end

    BLANK_TARGET    = "https://example.com"
    BLANK_HOST_LINE = "Host: example.com"

    # A ^N tab starts on the placeholder target and its `Host:` line. The first time the target
    # moves off it, the scaffold line follows, as `RepeaterView#sync_host_to_target_once` does
    # for a new Repeater tab: this tab had no such step, so a sweep of the real target carried
    # `Host: example.com`. One-shot, and only while the line is still the scaffold's: a Host
    # the operator typed is the payload. Called when focus leaves the target and at run prep.
    def sync_host_to_target_once : Nil
      return unless @link_host_to_target
      return if @target == BLANK_TARGET
      scheme, host, port = Repeater::FlowRequest.parse_target(Env.expand(@target))
      return if host.empty?
      @link_host_to_target = false
      idx = @editor.text.split('\n').index(BLANK_HOST_LINE)
      @editor.replace_line(idx, "Host: #{Repeater::FlowRequest.authority(scheme, host, port)}") if idx
    end

    def restore(rec : Store::FuzzSessionRecord) : Nil
      @target = rec.target
      @tcx = rec.target.size
      @http2 = rec.http2? && !rec.http3?
      @http3 = rec.http3?
      @sni = rec.sni || ""
      @scx = @sni.size
      @target_field = :url
      @editor.set_text(rec.template)
      # Provenance has to survive a restart, or a reopened capture silently becomes a
      # draft again.
      @evidence = rec.captured?
      @typed_binds = false
      seed_env_baseline
      @name = rec.name
      apply_config_json(rec.config)
      @last_synced_config = rec.config
      @focus = :template
      @loaded = true
      @dirty = false
    end

    # Live cross-session request-side sync. Updates target/template/config/flags
    # WITHOUT wiping focus, in-memory results, scroll/selection, or a running job.
    # Full restore() is project-open only (it forces focus=:template).
    def apply_peer_session(rec : Store::FuzzSessionRecord) : Nil
      @target = rec.target
      @tcx = @target.size
      @http2 = rec.http2? && !rec.http3?
      @http3 = rec.http3?
      @sni = rec.sni || ""
      @scx = @sni.size
      @target_field = :url
      # set_text zeroes the caret/scroll and clears undo, so it must only run on a REAL text
      # change. The compare is EXACT (`wire_text` is set_text's byte-for-byte inverse), the
      # same test RepeaterView#apply_request_fields makes: the template is persisted in wire
      # form now, so a normalized compare would be blind to a pure line-ending edit — which
      # is a real edit on a message — while an exact one is never falsely unequal.
      @editor.set_text(rec.template) if @editor.wire_text != rec.template
      # See restore. A captured seed with no flow stays one, and keeps the names it came with:
      # the row holds what the operator typed since beside them.
      seed = @evidence_env_seed if @evidence && rec.flow_id.nil?
      @evidence ||= rec.captured?
      seed_env_baseline(seed || @editor.wire_text)
      @name = rec.name
      apply_config_json(rec.config)
      @last_synced_config = rec.config
      @loaded = true
      @dirty = false
    end

    # True when the live view matches a store row's request-side fields (reconcile skip).
    # The template compare is EXACT — see apply_peer_session above; `template_text` is wire
    # form and is exactly what `update_fuzz_session` wrote, so the two can never disagree.
    def session_side_matches?(rec : Store::FuzzSessionRecord) : Bool
      @target == rec.target &&
        template_text == rec.template &&
        @http2 == (rec.http2? && !rec.http3?) && @http3 == rec.http3? &&
        (sni_override || "") == (rec.sni || "") &&
        (@name || "") == (rec.name || "") &&
        @last_synced_config == rec.config
    end

    # See `RepeaterView#captured_seed`.
    def captured_seed : String?
      @evidence ? @evidence_env_seed : nil
    end

    # The same request as `other`, with nothing run or loaded here yet.
    def idle_twin?(other : FuzzerView) : Bool
      !running? && result_count == 0 && target == other.target && template_text == other.template_text
    end

    # See `SeededSession#captured_ref`.
    def captured_ref : Int64?
      Store.captured_ref(captured_seed, template_text, markers: false)
    end

    # See `RepeaterView#typed_over_capture?`.
    def typed_over_capture? : Bool
      captured_seed.try { |seed| Store.typed_over?(template_text, seed, markers: false) } || false
    end

    protected getter? typed_binds : Bool

    # Content-only clone for sub-tab Duplicate: template + target + config/sets.
    # Does not copy run results, job state, or source flow linkage.
    def duplicate_from(src : FuzzerView) : Nil
      load_request(src.target, src.template_text, src.http2?, src.sni_override || "", src.http3?)
      # `load_request` cleared it; a content clone carries the SAME bytes, so it carries
      # the same provenance. (The clone has no `flow_id` row of its own, so `restore`
      # will read it back as a draft after a restart — that is the store's linkage, not
      # a claim about these bytes, and erring toward "draft" for a copy is the safe way.)
      @evidence = src.evidence?
      @typed_binds = src.typed_binds?
      seed_env_baseline(@evidence ? src.captured_seed || template_text : template_text)
      apply_config_json(src.config_json)
      @name = SubtabClone.copy_name(src.name)
      @dirty = true
      reset_results
      @result_io_state = ResultIoState::Idle
      @results_rev += 1
      @sel = 0
      @scroll = 0
      @running = false
      @stop_requested = false
      @job_id = 0
    end

    # What Reopen closed tab brings back of `src`: a duplicate under the tab's own name.
    def reopen_from(src : FuzzerView) : Nil
      duplicate_from(src)
      @name = src.name
    end

    # The bytes a closed tab keeps in memory.
    def held_bytes : Int64
      ClosedSubtabs.size_of(template_text, @target, config_json)
    end

    # --- persistence accessors ----------------------------------------------
    # `wire_text`, NOT `text`: this is what gets written to `fuzz_sessions.template`, so
    # persisting the LF projection would make the loss of a captured body's CRLFs SURVIVE a
    # restart — the run would then be wrong even after the send path was fixed. Wire form
    # round-trips exactly (`set_text` is `wire_text`'s inverse), and it is also what
    # `duplicate_from` and the reconstruction in `result_request` read.
    def template_text : String
      @editor.wire_text
    end

    def summary(max : Int32 = 28) : String
      line = (@editor.first_nonblank_line || "").strip
      parts = line.split(' ')
      s = "#{parts[0]?} #{parts[1]?}".strip
      s = "new" if s.empty?
      Chrome.clip_name(s, max)
    end

    # HTTP method from the template's request line — feeds the sub-tab filter's `method:`.
    def request_method : String
      (@editor.first_nonblank_line || "").strip.split(' ').first? || ""
    end

    def label(max : Int32 = 18) : String
      if (n = @name) && !(t = n.strip).empty?
        t.size > max ? "#{t[0, max - 1]}…" : t
      else
        summary(max)
      end
    end

    def clear_dirty : Nil
      @dirty = false
    end

    # After a successful save, record the config blob we just wrote so reconcile
    # can equality-skip without re-serializing (JSON field order may differ).
    def mark_config_synced(config : String) : Nil
      @last_synced_config = config
    end

    # --- focus ring ----------------------------------------------------------
    # Every focus change exits the ^S SNI sub-field — the rule `RepeaterView#set_focus`
    # states: SNI editing is an explicit per-visit sub-mode, so navigating away while in it
    # and coming back must not silently route URL keystrokes into @sni.
    # The ring's ends are entries too (`Runner#focus_advance` from the tab bar): `set_focus`
    # keeps INS when focus is already on TARGET, which is where a ring that left from TARGET
    # comes back to, so READ is set as `focus_resume` sets it.
    def focus_first : Nil
      set_focus(:target)
      focus_resume
    end

    def focus_last : Nil
      set_focus(:results)
      focus_resume
    end

    # Re-entry from the tab bar / strip: the pane stays, the SNI sub-field does not (the
    # rule above — going away and coming back must not route URL keystrokes into @sni).
    def focus_resume : Nil
      @target_field = :url
      @target_mode = InputMode::Read # a pane is entered in READ (i/↵ edits), however it was left
    end

    def focus_pane(pane : Symbol) : Nil
      return unless PANE_ORDER.includes?(pane)
      commit_chain_pane if @chain_focused
      set_focus(pane)
    end

    def focus_config : Nil
      commit_chain_pane if @chain_focused
      set_focus(:config)
      @cfg_row = 0 # land on the first payload set / the Add row
    end

    def pane_advance(dir : Int32) : Bool
      commit_chain_pane if @chain_focused
      if @focus == :detail
        set_focus(:results)
        return true
      end
      i = PANE_ORDER.index(@focus) || 0
      ni = i + dir
      return false if ni < 0 || ni >= PANE_ORDER.size
      set_focus(PANE_ORDER[ni])
      true
    end

    private def set_focus(pane : Symbol) : Nil
      sync_host_to_target_once if @focus == :target && pane != :target
      @target_mode = InputMode::Read if pane != :target # INS is per visit, as RepeaterView#set_focus
      @focus = pane
      @opened = nil # up to a window's worth of bytes
      @target_field = :url
    end

    def at_top? : Bool
      @focus == :target
    end

    def template_at_top? : Bool
      @editor.at_top?
    end

    def config_at_top? : Bool
      @cfg_row == 0
    end

    def results_at_top? : Bool
      @sel == 0
    end

    def set_preedit(text : String) : Nil
      if chain_pane_active?
        @chain_pane.set_preedit(text)
      elsif @focus == :template && template_insert?
        @editor.set_preedit(text)
      end
    end

    # --- READ / INS input modes (target + template panes) ---
    getter target_mode : InputMode
    getter template_mode : InputMode

    # The RESULT detail's caret + selection. Read off the pane that owns them now, rather than
    # being a second cursor beside it.
    def detail_cursor : ReadCursor
      @detail_read.cursor
    end

    # The READ-mode caret/selection over the TEMPLATE pane. Exposed like
    # `HistoryView#detail_read` so a wrap example can assert where a visual-row step landed in
    # BUFFER coordinates — the one thing a screen-cell assertion cannot distinguish from a
    # caret that stopped on the right cell of the wrong line.
    def template_read : ReadCursor
      @template_read.cursor
    end

    def target_insert? : Bool
      @target_mode == InputMode::Insert
    end

    def template_insert? : Bool
      @template_mode == InputMode::Insert
    end

    # `editing_sni?` rides along on :target the way RepeaterView's does: the SNI row takes
    # characters whenever it is the active field (`FuzzerController#edit_target` routes to
    # `edit_sni` before it consults the mode at all), and clicking the TARGET mode badge
    # while that row is open drops `@target_mode` to READ without closing it — which left
    # a field still swallowing letters while the shell believed a digit was the tab bar's.
    def pane_insert?(pane : Symbol) : Bool
      case pane
      when :template then template_insert? || chain_pane_active?
      when :target   then target_insert? || editing_sni?
      else                false
      end
    end

    def enter_target_insert! : Nil
      @target_mode = InputMode::Insert
      @target_read.clear_selection # INSERT edits move the text under a READ anchor
    end

    def exit_target_insert! : Nil
      @target_mode = InputMode::Read
    end

    # The template buffer READ-mode edits run against (`TabController#editor_text_buffer`).
    def read_edit_buffer : {TextArea, TextReadState}?
      @focus == :template ? {@editor, @template_read} : nil
    end

    # `snap`: see `RepeaterView#enter_request_insert!`.
    def enter_template_insert!(snap : Int32 = -1) : Nil
      @editor.snap_out_of_conceal(snap)
      @template_mode = InputMode::Insert
    end

    def exit_template_insert! : Nil
      @template_mode = InputMode::Read
      @editor.env_complete_close # no dangling $ENV dropdown once we leave insert mode
      # Carry an INS ⇧arrow selection over to READ — see TextReadState#adopt_editor_selection.
      @template_read.adopt_editor_selection(@editor)
    end

    # --- $ENV autocomplete in the template editor ---
    # True while the template is a live text editor (insert mode, not the CHAIN sub-pane) —
    # the state in which the $ENV dropdown and editor-style Tab apply (controller reads it too).
    def template_text_editing? : Bool
      @focus == :template && template_insert? && !chain_pane_active?
    end

    def template_env_completing? : Bool
      template_text_editing? && @editor.env_completing?
    end

    # The popup owns tab/↵/↑/↓/esc while open; accepting edits the buffer → mark dirty.
    def handle_template_env_complete_key(ev : Termisu::Event::Key) : Bool
      return false unless template_text_editing?
      before = @editor.edits
      handled = @editor.handle_env_complete_key(ev)
      @dirty = true if handled && @editor.edits != before
      handled
    end

    # Editor-style Tab: insert a literal tab into the template (no focus move).
    def template_tab_insert : Nil
      return unless template_text_editing?
      @editor.insert('\t')
      @editor.set_preedit("")
      @dirty = true
    end

    def detail_navigable? : Bool
      @focus == :detail
    end

    # The CHAIN sub-pane owns keyboard input (focused on the TEMPLATE column). The
    # controller routes template keys here when true.
    def chain_pane_active? : Bool
      @chain_focused && @focus == :template
    end

    # ^Q: focus the CHAIN pane for the marker under the template cursor. Returns a hint
    # string when it can't (surfaced by the controller), nil on success.
    def focus_chain_pane : String?
      return "move to the TEMPLATE pane first (↹)" unless @focus == :template
      chain = Fuzz::Template.chain_at(@editor.text, @editor.cursor_offset)
      return "put the cursor in a §…§ marker · #{mark_help}" if chain.nil?
      @chain_marker_cursor = @editor.cursor_offset
      @chain_pane.load(chain)
      @chain_focused = true
      nil
    end

    # "§N" label for the marker under the template cursor (1-based), or "§" when not in one.
    private def marker_label : String
      cur = @editor.cursor_offset
      idx = marker_spans.index { |(a, b)| a <= cur && cur <= b }
      idx ? "§#{idx + 1}" : "§"
    end

    # Guidance in a notice may outlive the pane that produced it. Name
    # the action when it has no direct binding in the current keymap.
    private def marker_action(id : String, example : String, action : String) : String
      return example unless reg = @registry
      Shortcut.direct(reg, id) || action
    end

    private def mark_help : String
      return "Template · ^A params · ^K word" unless reg = @registry
      auto = Shortcut.direct(reg, "fuzz.automark")
      word = Shortcut.direct(reg, "fuzz.mark-word")
      ["Template", auto ? "#{auto} params" : "Auto-mark params", word ? "#{word} word" : "Mark word"].join(" · ")
    end

    # --- marking -------------------------------------------------------------
    # Mark one named query, cookie or body parameter's value (`--param`). nil when the
    # request carries no such name, or already holds a marker.
    def mark_param(name : String) : String?
      before = @editor.text
      text = Fuzz::Template.auto_mark(before, Set{name})
      return nil if text == before
      @editor.remark_keeping_eols(text)
      @dirty = true
      "marked #{name}: add a payload set and run"
    end

    def auto_mark : String
      before = @editor.text
      text = Fuzz::Template.auto_mark(before)
      # `Template.auto_mark` is a deliberate no-op once ANY § is present — it will not
      # double-mark, and it must not clear the operator's own markers to re-derive them.
      # Say so instead of counting the markers in the UNCHANGED text and reporting them
      # as if this keystroke had placed them (mark_word already refuses honestly).
      if text == before
        n = Fuzz::Template.parse(before).position_count
        return "already marked (#{Gori.plural(n, "position")}) — Clear markers first to re-derive" unless n.zero?
        # A `§` with no POSITION around it — an escaped `§§`, which is what `#load` makes of
        # a capture's own `§`, or a half-open one the operator typed. `Template.auto_mark`
        # is a no-op on either, and the "nothing to mark" line below would be a plain untruth
        # about a request that visibly has a query string and a body full of values.
        return "§ here is literal (escaped §§) — auto-mark won't add positions; #{marker_action("fuzz.mark-word", "^K", "Mark word")} marks the token at the cursor" if Fuzz::Template.marker_bytes_in?(before.to_slice)
        return "nothing to auto-mark — no query, cookie or body values found"
      end
      @editor.remark_keeping_eols(text)
      @dirty = true
      n = Fuzz::Template.parse(text).position_count
      "auto-marked #{Gori.plural(n, "position")}#{auto_mark_breakdown(text)}"
    end

    # Cookie values are marked with the rest, and a sweep that also rewrites the session
    # cookie is rarely the one that was meant: say how many went there. `text` had no §
    # before this pass, so every § on the line is a delimiter.
    private def auto_mark_breakdown(text : String) : String
      head = text.partition(/\r?\n\r?\n/)[0]
      n = head.split('\n').skip(1).select(&.lstrip.downcase.starts_with?("cookie:")).sum(&.count(Fuzz::Template::MARKER)) // 2
      n.zero? ? "" : " · #{n} in Cookie"
    end

    # Flip the run transport between HTTP/1.1 and HTTP/2 (`^V`), picking which engine the
    # Sender dials and overriding the seed flow's protocol. Rewrites the request-line
    # version token to match (so a template seeded from an h2 flow doesn't ship a stray
    # "HTTP/2" once run over h1, and the `TEMPLATE (h2)` label agrees with the wire).
    #
    # Pressed on an HTTP/3 session it leaves HTTP/3 for HTTP/1.1, as the Repeater's does (#825).
    def toggle_http2 : Bool
      if @http3
        @http3 = false
      else
        @http2 = !@http2
      end
      retarget_template_version
      @dirty = true
      @http2
    end

    # Put the run on HTTP/3 or back on HTTP/1.1 (Protocol… → HTTP/3, #825), turning HTTP/2 off
    # on the way in, and rewrite the request line's version token as `^V` does.
    def toggle_http3 : Bool
      @http3 = !@http3
      @http2 = false if @http3
      retarget_template_version
      @dirty = true
      @http3
    end

    # Does the run send its template as a field list (HTTP/2 or HTTP/3) rather than h1 bytes?
    def field_framed? : Bool
      @http2 || @http3
    end

    private def retarget_template_version : Nil
      return unless first = @editor.text.split('\n', 2).first?
      if updated = Repeater::FlowRequest.retarget_version_line(first, @http2, @http3)
        @editor.replace_line(0, updated)
      end
    end

    # Reformat the template's BODY. Reads `wire_text` and splices the head back verbatim: a
    # pretty-print is an explicit request to rewrite the body, but it is not a licence to
    # re-encode the head's terminators — this is the one marking-adjacent transform whose line
    # count moves, so set_text_keeping_eols cannot cover it.
    def pretty_print_template : String?
      text = @editor.wire_text
      # `Env.head_body_separator`, the one boundary rule (the mixed `\n\r\n` included), in
      # BYTES: the separator is spliced back verbatim around the reformatted body.
      sep, sep_w = Env.head_body_separator(text.to_slice) || return "no request body"
      head = text.byte_slice(0, sep)
      separator = text.byte_slice(sep, sep_w)
      body = text.byte_slice(sep + sep_w)
      return "request body is empty" if body.strip.empty?

      if formatted_body = Pretty.format_request(head, body)
        # One ^Z, like the Repeater's pretty-print: `set_text` dropped the undo stack, so a
        # reformat the operator did not want could not be taken back.
        @editor.replace_all("#{head}#{separator}#{formatted_body}", 0)
        @dirty = true
        nil # success
      else
        "failed to pretty-print (unsupported or malformed body)"
      end
    end

    def mark_word : String
      return "mark word works on the TEMPLATE pane — Tab to it" unless @focus == :template
      before = @editor.text
      after = Fuzz::Template.mark_word(before, @editor.cursor_offset)
      return "no word at the cursor — place it on a token (or auto-mark)" if after == before
      @editor.remark_keeping_eols(after)
      @dirty = true
      Fuzz::Template.parse(after).position_count < Fuzz::Template.parse(before).position_count ? "unmarked position" : "marked position"
    end

    # Drop a single § marker at the cursor. Place two to bracket ANY region by hand:
    # ^K auto-expands to a whole token, but this gives byte-exact control over the
    # span — part of a token, or a region crossing delimiters that word-detection
    # would never pick. An odd marker count means a position is still "open"; move
    # the cursor and fire again to close it. (parse treats a dangling § as literal.)
    # Over a selection it is one press: the selection is the region.
    def insert_marker : String
      return "mark point works on the TEMPLATE pane — Tab to it" unless @focus == :template
      if span = (pane_insert?(:template) ? @editor.selection_span : @template_read.selection_span(@editor))
        case refused = mark_selection(span, live: true)
        when String then return refused
        when nil    then return "marked selection — #{Gori.plural(position_count, "position")}"
        end
      end
      if refused = place_marker
        return refused
      end
      if @editor.text.count(Fuzz::Template::MARKER).odd?
        "marker opened — move the cursor and mark again to close the region"
      else
        n = Fuzz::Template.parse(@editor.text).position_count
        "marked point — #{Gori.plural(n, "position")}"
      end
    end

    # The TEMPLATE selection, for an edit in place (Encode selection).
    def selection_edit : SelectionEdit?
      return nil unless @focus == :template
      SelectionEdit.at(@editor, @template_read, !pane_insert?(:template), request: true, markers: true,
        after: -> { @dirty = true; nil })
    end

    def clear_marks : String
      @prepared_count_key = ""
      @session_options.try do |options|
        options.auto_mark = false
        options.marks.clear
        options.messages.try(&.each(&.clear_marks))
      end
      # clear_markers renders the defaults inline — drops both the § delimiters AND any
      # ¦chain (a naive gsub("§","") would leave a stray value¦chain behind).
      @editor.remark_keeping_eols(Fuzz::Template.clear_markers(@editor.text))
      @dirty = true
      "cleared all § markers"
    end

    # Insert an OAST payload URL at the template caret (cross-tab "Insert OAST payload").
    # Only when the template pane is focused.
    def insert_oast_payload(url : String) : Bool
      return false unless @focus == :template
      @editor.insert_string(url)
      @editor.set_preedit("")
      @dirty = true
      true
    end

    def position_count : Int32
      marker_spans.size
    end

    # Cached `§…§` char-offset spans for the current template buffer, recomputed only
    # when the editor content changes (cheap Int compare on @editor.edits). marked_spans
    # is 1:1 with parse().positions, so `.size == position_count`. Backs the template
    # tint colours AND the config Sets→marker chips so the two can never disagree.
    private def marker_spans : Array({Int32, Int32})
      if @editor.edits != @marker_text_rev
        @marker_text_rev = @editor.edits
        @marker_spans = marker_regions.map { |(open, _, close)| {open, close + 1} }
      end
      @marker_spans
    end

    # Return the commands for an empty marker to the border. Only a
    # nonempty chain needs a tooltip over the next line of the editor.
    private def update_chain_peek(focused : Bool, typing : Bool) : HintRow?
      chain = chain_under_cursor if focused
      @editor.chain_peek_text = chain == "" ? nil : chain
      return unless chain
      commands = ChainPeek.hints(@registry, fuzzer: true, typing: typing, empty: chain.empty?)
      return commands if chain.empty?
      @editor.chain_peek_hint = commands
      nil
    end

    # Keep the empty marker's commands off the next line of the template.
    private def draw_chain_hint(screen : Screen, rect : Rect, row : HintRow?) : Nil
      return unless row && rect.w >= 12
      fit = row.fit(rect.w - 6)
      return if fit.width.zero?
      screen.fill(Rect.new(rect.x + 2, rect.bottom - 1, fit.width + 2, 1), Theme.bg)
      row.draw(screen, rect.x + 3, rect.bottom - 1, fit, bg: Theme.bg)
    end

    # The chain (`¦…`) of the marker under the cursor, or nil (not in a marker) / "" (marker,
    # no chain). Cached on {editor revision, cursor} so a stationary cursor doesn't re-join +
    # re-scan the whole template buffer every render frame the CHAIN pane is visible.
    private def chain_under_cursor : String?
      cur = @editor.cursor_offset
      if @editor.edits != @chain_rev || cur != @chain_cursor
        @chain_rev = @editor.edits
        @chain_cursor = cur
        @chain_cache = marker_spans.empty? ? nil : Fuzz::Template.chain_at(@editor.text, cur, marker_spans)
      end
      @chain_cache
    end

    # {open, sep, close} regions cached on the editor revision — the template tint reads them
    # every render, and `marker_spans` is derived from them.
    private def marker_regions : Array({Int32, Int32, Int32})
      if @editor.edits != @marker_regions_rev
        @marker_regions_rev = @editor.edits
        @marker_regions_cache = Fuzz::Template.marker_regions(@editor.text)
      end
      @marker_regions_cache
    end

    # --- run lifecycle -------------------------------------------------------

    # The running engine, so ^X can reach it directly. Set by FuzzerController#start_run
    # before the run fiber is spawned; mirrors `DiscoverRun#engine`, which is the one tab
    # that already did this and the reason its stop is prompt.
    property engine : Fuzz::Engine? = nil

    def stop_requested? : Bool
      @stop_requested
    end

    # Stop NOW, not at the next event.
    #
    # The flag alone was reaching the engine only through `engine.stop if v.stop_requested?`
    # inside the controller's `engine.run { }` block — so it took effect only when the next
    # event arrived, and there are windows with no events at all. `calibrate_baseline` runs
    # BEFORE `engine.run` is ever called, so a ^X during auto-calibrate stopped nothing: the
    # remaining calibration requests went out and then a full sweep STARTED, after the
    # operator had asked to stop. For a tool whose contract is that the operator decides what
    # leaves the machine (P4), that is a correctness bug, not a latency one.
    def request_stop : Nil
      @stop_requested = true
      @engine.try(&.stop)
    end

    def begin_run(total : Int64?) : Nil
      @run_generation += 1
      reset_results
      @result_io_state = ResultIoState::Spooling
      @run_template = @pending_template         # freeze the template these results are rendered against
      @run_policy = @pending_policy             # ...and the CL knobs + retention its generator ran under
      @run_auto_encode = @pending_auto_encode   # ...and the positions it percent-encoded for
      @run_reframe_grpc = @pending_reframe_grpc # ...and whether it re-length-prefixed gRPC
      @run_grpc_fields = @pending_grpc_fields   # ...and the schema-known gRPC fields it swept
      @results_rev += 1
      # A fresh run reuses result indices from 0, so drop the {pane, index}-keyed detail
      # cache — otherwise an old row's lines could survive under a colliding new index.
      # `@detail_source_lines` goes with it: dropping the cache alone would already force a
      # rebuild (and so a re-source, the Array being new), but tying the two together keeps
      # the "the pane is pointed at THAT Array" invariant readable in one place.
      drop_detail_caches
      @sel = 0
      @scroll = 0
      @running = true
      @stop_requested = false
      labels = @pending_labels || form_run_labels
      @pending_labels = nil
      @run_selective = labels.selective
      @run_total = total
      @run_started_at = Time.utc.to_unix_ms * 1000_i64
      @run_clock_from = Time.instant
      @run_status = "running"
      @run_target = labels.target
      @run_http2 = labels.http2
      @run_http3 = labels.http3
      @run_sni = labels.sni
      @run_mode = labels.mode
      @run_group_size = Fuzz.group_size(labels.mode)
      @run_tls_preset = labels.tls_preset
      @run_websocket = @pending_websocket
      @run_verbatim = labels.verbatim
      @run_max_requests = labels.max_requests
      @run_keep = labels.keep
      @run_extractors = labels.extractors
      @run_rules = labels.rules
      @run_stop_idx = nil
      @run_edit_mark = edit_mark(@sets.dup)
      @next_run_noticed = false
      @saved_run_id = nil
      @failed_save_run_id = nil
      @loaded_saved_run = false
      @progress = Fuzz::Progress.new(0_i64, total, 0_i64, 0_i64)
      clear_detail_decode # a new run reuses request indices → drop the old decode cache
    end

    # What a run is labelled, counted and saved under. Frozen in `build_engine` from the plan's
    # own `Config`/`Matcher` copies, NOT read off the form in `begin_run`: the RUN FUZZ confirm
    # sits between the two, and the peer reconcile keeps applying rows under it, so a form read
    # there could save a run as `cluster-bomb` while the engine swept the confirmed sniper.
    record RunLabels, mode : String, tls_preset : String?, max_requests : Int64?,
      keep : Fuzz::Keep, selective : Bool, extractors : Array(Fuzz::Extractor), rules : Array(String?),
      target : String, http2 : Bool, sni : String?, http3 : Bool, verbatim : Bool = false

    private def run_labels(mode : String, config : Fuzz::Config, matcher : Fuzz::Matcher) : RunLabels
      RunLabels.new(mode, config.tls_preset, config.max_requests, config.keep,
        matcher.selective?, matcher.extractors, rule_mark,
        target_origin, @http2, sni_override, @http3)
    end

    # The fallback for a `begin_run` no build preceded (a focused spec). The form's matcher
    # flag OR its config's, since `Plan.build` syncs the two only on the run's copy.
    private def form_run_labels : RunLabels
      labels = run_labels(Fuzz.run_label(@config.mode, @config.race_count, grouped_run?), @config, @matcher)
      labels.copy_with(selective: labels.selective || @config.auto_calibrate?)
    end

    # TARGET, TEMPLATE text, payload sets, Mode and Together stay editable mid-run, but the run snapshotted
    # them at start, so an edit only reaches the NEXT run. Compared against the start mark rather
    # than flagged at each edit site: the template alone has a dozen writers (keys, paste, marks,
    # undo, ^V, replace), and a missed one would silently drop the badge.
    alias EditMark = {Int32, String, String?, Array(SetSpec), Fuzz::Mode, Int32?}

    private def edit_mark(sets : Array(SetSpec) = @sets) : EditMark
      {@editor.edits, @target, sni_override, sets, @config.mode, @config.race_count}
    end

    def edited_since_run_start? : Bool
      return false unless @running && (mark = @run_edit_mark)
      mark != edit_mark
    end

    # True once per run, on the first tick an edit has landed — the controller's toast.
    def take_next_run_notice : Bool
      return false if @next_run_noticed || !edited_since_run_start?
      @next_run_noticed = true
    end

    def finish_run(status : String? = nil, archive_ready : Bool = true,
                   stop_idx : Int64? = nil) : Nil
      @running = false
      if value = status
        @run_status = value
      end
      # Only a `condition_met` ending has a stop row — the same rule the Store's terminal
      # update applies, so the live pane and the run ⇧E saves cannot disagree about it.
      @run_stop_idx = @run_status == "condition_met" ? stop_idx : nil
      @result_io_state = archive_ready ? ResultIoState::Ready : ResultIoState::Failed
    end

    def terminal_status(progress : Fuzz::Progress, stopped : Bool, errored : Bool = false,
                        stop_reason : String? = nil) : String
      Fuzz.terminal_status(progress, stopped, @run_max_requests, errored, stop_reason)
    end

    # The engine's counters, which run ahead of the rows still queued behind them. They stay
    # apart from the row counts below: raising those to `p.sent` counted the queued rows twice.
    def apply_progress(p : Fuzz::Progress) : Nil
      @progress = p
    end

    def append_result(r : Fuzz::Result) : Nil
      @run_result_count += 1
      @run_matched_count += 1 if r.matched?
      @run_error_count += 1 if r.error
      @run_failed_count += 1 if r.failed?
      @clusters.add(r)
      # The window keeps index order, so a concurrent run's late result lands ABOVE rows
      # already drawn (#1432). In the identity view that shifts every row below it by one;
      # follow the selected row, unless the cursor is still resting at the top, and the viewport
      # when the row lands above it. Eviction then
      # shifts all of them back by what left the front — a late row older than a full
      # window's first lands at 0 and is evicted at once, which nets to no move.
      identity = @sort == :index && !@matched_only && !@grouped
      if identity
        at = @result_window.insertion_point(r.index)
        @sel += 1 if cursor_follows?(at)
        @scroll += 1 if at < @scroll
      end
      evicted = @result_window.append(r)
      if evicted > 0 && identity
        @sel = {@sel - evicted, 0}.max
        @scroll = {@scroll - evicted, 0}.max
      end
      @results_rev += 1
    end

    private def cursor_follows?(inserted_at : Int32) : Bool
      inserted_at <= @sel && @sel < @results.size && !cursor_resting?
    end

    def matched_count : Int64
      {@run_matched_count, @progress.try(&.matched) || 0_i64}.max
    end

    # Did this run carry a match/filter rule or calibration? Without one every response
    # passes, so `9 hit` beside `9 sent` reads as nine findings and means none. Fixed at
    # `begin_run`, as the rest of the run's frozen settings are: editing a rule afterwards
    # does not re-judge rows already drawn. A restored run carries its own answer (V60); one
    # saved before that was recorded keeps `hit`.
    getter? run_selective : Bool = true

    # The form's match rule, one slot per dimension, and calibration. The regexes are the typed
    # text: the compiled ones only follow at build or save time.
    private def rule_mark : Array(String?)
      m = @matcher
      [m.match_status, m.filter_status, m.match_grpc, m.filter_grpc, m.match_size, m.filter_size,
       m.match_words, m.filter_words, m.match_lines, m.filter_lines, m.match_time, m.filter_time,
       m.match_header, m.filter_header, @s_m_regex, @s_f_regex,
       @config.auto_calibrate? ? "calibrate" : nil].map(&.presence)
    end

    # The mark a reopened run is compared by. It kept only whether it had a rule, not which: a
    # form that disagrees on that has changed, and any other is told from the next edit on.
    private def saved_rule_mark(had_rule : Bool?) : Array(String?)
      now = rule_mark
      return now if had_rule.nil? || had_rule == !now.compact.empty?
      had_rule ? [] of String? : now.map { nil.as(String?) }
    end

    # Whether the hits in RESULTS answer another rule than the one now set. Only a new run
    # judges by an edited rule, so nothing in the rows can show that.
    def rules_changed? : Bool
      return false if @running || result_count == 0
      (ran = @run_rules) ? ran != rule_mark : false
    end

    # The tally beside `N sent`: the hits, or the reason there are none to count.
    def hit_label : String
      @run_selective ? "#{matched_count} hit" : "no match rule"
    end

    def result_count : Int64
      {@run_result_count, @progress.try(&.sent) || 0_i64}.max
    end

    def error_count : Int64
      {@run_error_count, @progress.try(&.errors) || 0_i64}.max
    end

    # Rows that failed, the unit `Fuzz.all_failed?` compares to `result_count`.
    def failed_count : Int64
      {@run_failed_count, @progress.try(&.failed) || 0_i64}.max
    end

    # Rows the origin answered as a rate limit (`Fuzz::Progress#limited`).
    def limited_count : Int64
      @progress.try(&.limited) || 0_i64
    end

    def retained_result_count : Int32
      @results.size
    end

    # Also true for a grouped header drawn from its cluster's own metrics-only representative
    # (#1351) — the window no longer holds that row, so neither pane has its bytes to show and
    # no Repeater/Comparer seed may be cut from it.
    def result_display_truncated?(result : Fuzz::Result) : Bool
      if row = opened_row(result)
        return row.projected || row.outside
      end
      @result_window.projected?(result.index) || outside_window?(result)
    end

    # A grouped header whose representative has left the display window (#1351).
    def outside_window?(result : Fuzz::Result) : Bool
      if row = opened_row(result)
        return row.outside
      end
      @grouped && @outside_reps.includes?(result.index)
    end

    # The row the detail shows, and what the window said of it when it was opened. A live run
    # evicts the oldest rows, so the row under the cursor could leave the window while it was
    # being read: the detail then drew another answer, and Send to Repeater took that one.
    private record OpenedRow, result : Fuzz::Result, projected : Bool, outside : Bool

    # The opened row, when the detail is up (and shows `result`, when one is given).
    private def opened_row(result : Fuzz::Result? = nil) : OpenedRow?
      return nil unless @focus == :detail && (row = @opened)
      row if result.nil? || result.index == row.result.index
    end

    def results_windowed? : Bool
      result_count > retained_result_count
    end

    # A finished run whose rows say something a re-run would lose: hits under a real match rule
    # (with no rule every row "matches", which is no finding), or the row its stop condition
    # tripped on. `FuzzerController#fuzz_run` asks before replacing only these.
    def results_have_findings? : Bool
      (@run_selective && matched_count > 0) || !@run_stop_idx.nil?
    end

    # The hits of a run the project does not hold, for the exit prompts. A run that is still
    # going counts too: leaving stops it. A stop condition's row counts as one.
    def unsaved_hits : Int64
      return 0_i64 if @saved_run_id || !results_have_findings?
      @run_selective ? {matched_count, 1_i64}.max.to_i64 : 1_i64
    end

    def results_saveable? : Bool
      !@running && @result_io_state == ResultIoState::Ready && @saved_run_id.nil? && result_count > 0
    end

    def saving_results? : Bool
      @result_io_state == ResultIoState::Saving
    end

    def loading_results? : Bool
      @result_io_state == ResultIoState::Loading
    end

    def archive_failed? : Bool
      @result_io_state == ResultIoState::Failed
    end

    def saved_run_id : Int64?
      @saved_run_id
    end

    def failed_save_run_id : Int64?
      @failed_save_run_id
    end

    def run_generation : Int64
      @run_generation
    end

    # Claim the result pane for one async history load. A second load or a new run advances
    # the token again, so an older completion cannot overwrite the later choice.
    def reserve_result_load : Int64
      @load_return_state = @result_io_state
      @result_io_state = ResultIoState::Loading
      @run_generation += 1
    end

    def fail_result_load : Nil
      @result_io_state = @load_return_state
    end

    def begin_results_save : Nil
      @result_io_state = ResultIoState::Saving
    end

    def finish_results_save(id : Int64?, failed_id : Int64? = nil) : Nil
      @result_io_state = id ? ResultIoState::Saved : ResultIoState::Ready
      @saved_run_id = id
      @failed_save_run_id = failed_id
      @loaded_saved_run = false if id
    end

    def saved_run_meta(session_id : Int64?) : Fuzz::SavedRunMeta
      Fuzz::SavedRunMeta.new(session_id, @run_target, @run_mode, @run_total,
        created_at: @run_started_at, http2: @run_http2, http3: @run_http3, sni: @run_sni,
        tls_preset: @run_tls_preset, websocket: @run_websocket, surface: "tui",
        source_ref: "tui:#{session_id}:#{@run_started_at}", keep: @run_keep.label,
        extractors: Fuzz::Extractor.to_json(@run_extractors), match_rules: @run_selective)
    end

    def saved_run_counters : {Int64, Int64, Int64, String}
      progress = @progress
      sent = {progress.try(&.sent) || 0_i64, @run_result_count}.max
      matched = {progress.try(&.matched) || 0_i64, @run_matched_count}.max
      errors = {progress.try(&.errors) || 0_i64, @run_error_count}.max
      status = @run_status.empty? ? "done" : @run_status
      {sent, matched, errors, status}
    end

    # Compatibility seam for focused view specs and small direct callers. Production restore
    # performs this conversion in the background and calls the Result overload with a bounded
    # window, so large saved runs are never materialized here.
    def load_saved_run(run : Store::FuzzRunRecord,
                       records : Array(Store::FuzzResultRecord)) : Nil
      window = FuzzerResultWindow.new
      clusters = Fuzz::Clusters.new
      extractors = Fuzz::Extractor.of_run(run.extractors)
      records.each do |record|
        result = Fuzz::Persistence.result(record, extractors)
        clusters.add(result)
        window.append(result)
      end
      load_saved_run(run, window, clusters)
    end

    # The production restore path. It takes the WINDOW the reader fiber filled, not its rows:
    # `adopt` carries the projection marks across, and re-appending already-projected rows
    # would drop them (see `FuzzerResultWindow#adopt`).
    #
    # `clusters` is the reader's aggregate over EVERY stored row of the run, not just the
    # window's; without one (a caller that only has the window) the window is grouped.
    #
    # `focus: false` is for a restore nobody asked for that lands while the operator is in the
    # pane: with the focus moved, the template text they type runs as RESULTS and Global keys.
    def load_saved_run(run : Store::FuzzRunRecord, window : FuzzerResultWindow,
                       clusters : Fuzz::Clusters? = nil, *, focus : Bool = true) : Nil
      @run_generation += 1
      @result_window.adopt(window)
      reset_clusters(clusters || Fuzz::Clusters.new.tap { |c| window.rows.each { |row| c.add(row) } })
      apply_saved_run(run)
      @focus = :results if focus
    end

    def load_saved_run(run : Store::FuzzRunRecord, rows : Array(Fuzz::Result)) : Nil
      @run_generation += 1
      @result_window.clear
      reset_clusters
      rows.each do |row|
        @clusters.add(row)
        @result_window.append(row)
      end
      apply_saved_run(run)
      @focus = :results
    end

    private def apply_saved_run(run : Store::FuzzRunRecord) : Nil
      @filed_flows = {} of Int64 => Int64
      @run_selective = run.match_rules != false
      @run_result_count = run.sent
      @run_matched_count = run.matched
      @run_error_count = run.errors
      @run_failed_count = run.errors
      @results_rev += 1
      @run_total = run.total
      @progress = Fuzz::Progress.new(run.sent, run.total, run.matched, run.errors)
      @run_started_at = run.created_at
      @run_status = run.status
      @run_target = run.target
      @run_http2 = run.http2?
      @run_http3 = run.http3?
      @run_sni = run.sni
      @run_mode = run.mode
      @run_group_size = Fuzz.group_size(run.mode)
      @run_tls_preset = run.tls_preset
      @run_websocket = run.websocket?
      @run_verbatim = false
      @run_keep = Fuzz::Keep.parse?(run.keep) || Fuzz::Keep::All
      @run_extractors = run.extractors ? Fuzz::Extractor.of_run(run.extractors) : [] of Fuzz::Extractor
      @run_rules = saved_rule_mark(run.match_rules)
      @run_stop_idx = run.stop_idx
      @saved_run_id = run.id
      @failed_save_run_id = nil
      @loaded_saved_run = true
      @result_io_state = ResultIoState::Saved
      @running = false
      @sel = 0
      @scroll = 0
      drop_detail_caches
      clear_detail_decode
    end

    def forget_saved_run(id : Int64) : Nil
      if @failed_save_run_id == id
        @failed_save_run_id = nil
        return
      end
      return unless @saved_run_id == id
      if @loaded_saved_run
        @run_generation += 1
        reset_results
        @results_rev += 1
        @progress = nil
        @run_total = nil
        @run_stop_idx = nil
        @run_status = "" # the RESULTS border's ending chip belonged to the run just dropped
      end
      @saved_run_id = nil
      @loaded_saved_run = false
      @result_io_state = ResultIoState::Idle
    end

    # --- config pane (calm summary) ------------------------------------------
    # A single row cursor @cfg_row (↑/↓) walks: one row per payload set, then the
    # Add / Mode / Together / Advanced rows (Run is the TEMPLATE border's RUN badge now, not a
    # cursor row). There is NO text field and NO caret in-pane — all text entry lives in the
    # Set / Advanced overlays and Together's prompt — so ←/→ can only ever cycle (Mode,
    # Together), which removes the old caret-vs-cycle overload and the axis mismatch.
    CONFIG_TAIL = [:add, :mode, :together, :advanced]

    private def config_row_count : Int32
      @sets.size + CONFIG_TAIL.size
    end

    # The kind of row under the cursor: :set | :add | :mode | :together | :advanced. (Run is no longer a
    # config row — it moved to the TEMPLATE border's RUN badge.)
    def config_row : Symbol
      @cfg_row < @sets.size ? :set : (CONFIG_TAIL[@cfg_row - @sets.size]? || :advanced)
    end

    # The payload-set index under the cursor, or nil when the cursor is on a tail row.
    def current_set_index : Int32?
      @cfg_row < @sets.size ? @cfg_row : nil
    end

    # ↑/↓ — move the row cursor.
    def form_move(d : Int32) : Nil
      @cfg_row = (@cfg_row + d).clamp(0, {config_row_count - 1, 0}.max)
    end

    # ←/→ — cycle Mode or Together; a no-op on every other row.
    def form_adjust(d : Int32) : Nil
      case config_row
      when :mode     then cycle_mode(d)
      when :together then cycle_together(d)
      end
    end

    # Del/⌫ on a set row — remove that set.
    def form_delete : Nil
      if i = current_set_index
        remove_set(i)
      end
    end

    # ⇧K/⇧J on a set row — swap it with its neighbour and follow it. A set's number is the `§`
    # position it feeds (Pitchfork, Cluster bomb), so this re-pairs the two. False, with
    # nothing changed, off a set row and at either end of the list.
    def move_set(d : Int32) : Bool
      i = current_set_index || return false
      j = i + d
      return false unless 0 <= j < @sets.size
      @session_unread.delete("sets")
      @sets.swap(i, j)
      @cfg_row = j
      @dirty = true
    end

    # The payload sets, for the Set overlay to seed an edit and the engine to build.
    def set_specs : Array(SetSpec)
      @sets
    end

    # Apply the Set overlay's result: append (edit_index nil) or replace an existing
    # set. A nil spec (blank required input) leaves @sets unchanged.
    def apply_set(edit_index : Int32?, spec : SetSpec?) : Nil
      return unless spec
      @session_unread.delete("sets")
      if i = edit_index
        @sets[i] = spec if 0 <= i < @sets.size
      else
        @sets << spec
        @cfg_row = @sets.size - 1 # land on the just-added set
      end
      @cfg_row = @cfg_row.clamp(0, {config_row_count - 1, 0}.max)
      @dirty = true
    end

    private def remove_set(i : Int32) : Nil
      return unless 0 <= i < @sets.size
      @session_unread.delete("sets")
      @sets.delete_at(i)
      @cfg_row = @cfg_row.clamp(0, {config_row_count - 1, 0}.max)
      @dirty = true
    end

    private def cycle_mode(d : Int32) : Nil
      modes = [Fuzz::Mode::Sniper, Fuzz::Mode::BatteringRam, Fuzz::Mode::Pitchfork, Fuzz::Mode::ClusterBomb]
      i = modes.index(@config.mode) || 0
      @config.mode = modes[(i + d) % modes.size]
      @session_unread.delete("mode")
      @dirty = true
    end

    # ⏎ on the Mode row — cycle forward (mirrors form_adjust(1)).
    def cycle_mode_forward : Nil
      cycle_mode(1)
    end

    # The sizes → steps through on the Together row; ↵ types any other.
    TOGETHER_STEPS = [0, 2, 5, 10, 20, 50, Fuzz::Engine::MAX_RACE_SIZE]

    private def cycle_together(d : Int32) : Nil
      size = @config.race_count || 0
      step = if d > 0
               TOGETHER_STEPS.find { |n| n > size } || 0
             else
               TOGETHER_STEPS.reverse_each.find { |n| n < size } || TOGETHER_STEPS.last
             end
      self.together = step
    end

    # How many requests go out at once; 0 sends them on their own, `Concurrency` at a time.
    def together=(size : Int32) : Nil
      @config.race_count = size > 0 ? size : nil
      @session_unread.delete("race_count")
      @dirty = true
    end

    # The payloads go out in groups. With a size and nothing to place, the run is one group of
    # copies of the request: the rule `Fuzz::Plan.build` applies.
    def grouped_run? : Bool
      !@config.race_count.nil? && !@sets.empty? && (run_position_count > 0 || repeat_run?)
    end

    # --- advanced overlay bridge ---------------------------------------------
    # Read the current advanced knobs for FuzzAdvancedOverlay to seed from.
    def advanced_snapshot : AdvancedSnapshot
      AdvancedSnapshot.new(
        conc: @s_conc, rate: @s_rate, timeout: @s_timeout, retries: @s_retries,
        max_requests: @s_max_req,
        follow: @config.follow_redirects?, calibrate: @config.auto_calibrate?,
        keep_alive: @config.keep_alive?, update_cl: @config.update_content_length?,
        reframe_grpc: @config.reframe_grpc?,
        m_status: @matcher.match_status || "", m_size: @matcher.match_size || "",
        m_words: @matcher.match_words || "", m_regex: @s_m_regex,
        f_status: @matcher.filter_status || "", f_size: @matcher.filter_size || "",
        f_words: @matcher.filter_words || "", f_regex: @s_f_regex,
        grpc_fields: @s_grpc_fields,
        tls_preset: @config.tls_preset || "",
        m_time: @matcher.match_time || "", f_time: @matcher.filter_time || "",
        stop_after: @s_stop_after, stop_on: @s_stop_on,
        keep_interesting: @config.keep.interesting?,
        macro_steps: @s_macro_steps, macro_every: @s_macro_every,
        macro_expect: @s_macro_expect, macro_on_failure: @s_macro_on_failure,
        plan_options: @session_options.try(&.to_json) || @session_options_raw || "",
        m_header: @matcher.match_header.to_s, f_header: @matcher.filter_header.to_s,
        m_grpc: @matcher.match_grpc.to_s, f_grpc: @matcher.filter_grpc.to_s,
        backoff: @config.limit_backoff?)
    end

    # Write the overlay's edited knobs back into the engine buffers (regexes stay as
    # source strings, compiled by commit_buffers at build/persist time — unchanged).
    def apply_advanced(s : AdvancedSnapshot) : Nil
      @s_conc = s.conc
      @s_rate = s.rate
      @s_timeout = s.timeout
      @s_retries = s.retries
      @s_max_req = s.max_requests
      @config.follow_redirects = s.follow
      @config.auto_calibrate = s.calibrate
      @matcher.auto_calibrate = s.calibrate
      @config.keep_alive = s.keep_alive
      @config.update_content_length = s.update_cl
      # Straight through to the ONE engine that implements it (`Fuzz::Generator#emit`, via
      # `Plan.build`) — the view neither reframes nor decides what is reframable. Default
      # false, matching `gori run fuzz` / MCP `fuzz_start`; see DESIGN.md §7.
      @config.reframe_grpc = s.reframe_grpc
      @matcher.match_status = blank_nil(s.m_status)
      @matcher.match_size = blank_nil(s.m_size)
      @matcher.match_words = blank_nil(s.m_words)
      @session_unread.delete("match_regex") if s.m_regex != @s_m_regex
      @s_m_regex = s.m_regex
      @matcher.filter_status = blank_nil(s.f_status)
      @matcher.filter_size = blank_nil(s.f_size)
      @matcher.filter_words = blank_nil(s.f_words)
      @session_unread.delete("filter_regex") if s.f_regex != @s_f_regex
      @s_f_regex = s.f_regex
      @s_grpc_fields = s.grpc_fields
      # Normalised, not stored as typed: "" and "  " both mean "no override", and a
      # `"Chrome "` must be the same policy as a `"chrome"` or the two dial two SSL contexts
      # for one intent. An unknown NAME survives — `Fuzz::Plan.build` refuses it when the run
      # starts, which is where the operator finds out, rather than here where a silent clear
      # would leave the row empty and the sweep looking like it was never asked.
      @config.tls_preset = Settings.tls_preset_normalize(s.tls_preset)
      # Milliseconds, evaluated over the round trip — the dimension a time-based blind
      # payload is the only evidence for (see `Fuzz::Matcher#match_time`).
      @matcher.match_time = blank_nil(s.m_time)
      @matcher.filter_time = blank_nil(s.f_time)
      @matcher.match_header = blank_nil(s.m_header)
      @matcher.filter_header = blank_nil(s.f_header)
      @matcher.match_grpc = blank_nil(s.m_grpc)
      @matcher.filter_grpc = blank_nil(s.f_grpc)
      @config.limit_backoff = s.backoff
      # `stop_on` buffers stay as typed — `commit_buffers` compiles them at build/persist time,
      # so a half-typed condition never breaks the overlay. `keep` is a plain policy the archive
      # reads (`Fuzz::Keep`); the toggle picks between its two values.
      @s_stop_after = s.stop_after
      @s_stop_on = s.stop_on
      @config.keep = s.keep_interesting ? Fuzz::Keep::Interesting : Fuzz::Keep::All
      @s_macro_steps = s.macro_steps
      @s_macro_every = s.macro_every
      @s_macro_expect = s.macro_expect
      @s_macro_on_failure = s.macro_on_failure
      apply_session_options(s.plan_options)
      @dirty = true
    end

    private def apply_session_options(raw : String) : Nil
      Fuzz::SessionOptions.new.apply_config(@config) if @session_options
      @session_options_raw = raw.presence
      @session_options_error = nil
      @session_options = raw.blank? ? nil : Fuzz::SessionOptions.from_json(raw)
      @prepared_count_key = ""
    rescue ex
      @session_options = nil
      @session_options_error = "saved Fuzzer options cannot be read: #{ex.message}"
    end

    private def blank_nil(s : String) : String?
      s.strip.empty? ? nil : s
    end

    # --- run-count estimate --------------------------------------------------
    # The "Run · N requests" figure for the summary's Run row, memoized on a cheap
    # signature (mode + set specs + marker count) so it never rebuilds sources per
    # frame. nil when the size is unknown (empty/invalid config, or an overflowing
    # cluster-bomb / brute set) → the Run row omits the count.
    def run_request_count : Int64?
      # The RAW field row, not the parsed list: this runs on the render fiber every frame and
      # `grpc_field_specs` allocates, while the string it splits is the thing that actually
      # changes. (`position_count` is memoized on the editor revision for the same reason.)
      #
      # The sets are compared as they are: an unedited one is the same String, so a list of
      # 100,000 values costs a pointer comparison and not the text of all of them.
      sig = {@config.mode, run_position_count, @s_grpc_fields}
      return @run_count_cache if sig == @run_count_sig && @sets == @run_count_sets
      @run_count_sig = sig
      @run_count_sets = @sets.dup
      @run_count_cache = compute_run_count
    end

    # The run's TOTAL positions: the `§…§` markers PLUS the named gRPC field positions, which
    # `Fuzz::Plan` appends to the same index space. `position_count` stays the marker count —
    # it backs the template tint and the Sets→marker chips, which are about markers — so the
    # estimate asks this instead. Without it a field-only sweep reported `Run · 0 requests`
    # for a run that was about to send one per payload.
    private def run_position_count : Int32
      count = position_count
      if options = @session_options
        key = "#{@editor.edits}|#{Env.highlight_rev}|#{options.object_id}"
        if key != @prepared_count_key
          @prepared_count_key = key
          @prepared_count = options.position_count(@editor.wire_text, @evidence, field_framed?, operator_env_vars)
        end
        count = @prepared_count
      end
      count + (grpc_field_specs.size rescue 0)
    end

    # The first thing a run still lacks, in the order `Fuzz::Plan.build` refuses them; nil for
    # a Together run, which sends copies of the request when it has nothing to place. Read on every frame of an empty
    # RESULTS pane, so it asks whether a gRPC field is named without building the list
    # `grpc_field_specs` does.
    def run_step : TrafficEmptyState::FuzzStep?
      return nil if @config.race_count
      return TrafficEmptyState::FuzzStep::Mark if run_position_count == 0 && !repeat_run?
      @sets.empty? ? TrafficEmptyState::FuzzStep::Payloads : TrafficEmptyState::FuzzStep::Run
    end

    # Only null sets: `Fuzz::Plan` runs that with no position, repeating the request as it is.
    private def repeat_run? : Bool
      !@sets.empty? && @sets.all? { |s| s.kind == :null }
    end

    private def compute_run_count : Int64?
      return estimated_set_size(@sets[0]) if run_position_count == 0 && repeat_run?
      return nil if @sets.empty? || run_position_count == 0
      sizes = @sets.map { |s| estimated_set_size(s) }
      return nil if sizes.any?(Nil) # any unknown / overflowing size → unknown total
      run_count_for_mode(sizes.compact)
    rescue
      nil
    end

    # Only line-count a wordlist this small on the render fiber; anything larger
    # reports "unknown" for the live estimate rather than freezing the UI.
    COUNT_FILE_CAP = 8_i64 * 1024 * 1024

    # A set's payload count for the LIVE Run-row estimate. `run_request_count` runs on
    # the render fiber, so a wordlist file is counted only when it's a regular file
    # within COUNT_FILE_CAP — a rockyou-scale file would freeze the UI for seconds
    # (re-read on every Mode cycle) and a non-regular path (/dev/zero, a FIFO) would
    # block forever. Those report nil → the Run row just omits the count; the exact
    # total is still computed off this path when the run actually starts.
    private def estimated_set_size(s : SetSpec) : Int64?
      # A project set is a read of the store: never on the render fiber, every frame. Its size is
      # known when the run is built (`Plan.build` resolves it), which is when the confirm and the
      # run-start line say it.
      return nil if s.kind == :project
      if s.kind == :file
        # The file the engine will open, not the text in the field: a bare name is a catalog list
        # (`Fuzz::WordlistFile` resolves it the same way), and stat'ing it from the working
        # directory would drop the count for every list the completion inserts by name.
        info = File.info?(Gori::WordlistCatalog.resolve_path(s.value))
        return nil unless info && info.type.file? && info.size <= COUNT_FILE_CAP
      end
      Fuzz::PayloadSet.new(build_source(s)).size
    end

    private def run_count_for_mode(ns : Array(Int64)) : Int64?
      first = ns.first? || 0_i64
      case @config.mode
      when .sniper?        then mul_checked(run_position_count.to_i64, first)
      when .battering_ram? then first
      when .pitchfork?     then (0...run_position_count).min_of? { |i| ns[i]? || first } || 0_i64
      else                      combos(ns) # cluster-bomb ∏Nᵢ
      end
    end

    # ∏ of the per-position set sizes (cluster-bomb), nil on Int64 overflow.
    private def combos(ns : Array(Int64)) : Int64?
      total = 1_i64
      (0...run_position_count).each do |i|
        n = ns[i]? || ns.first? || 0_i64
        total = mul_checked(total, n) || return nil
      end
      total
    end

    private def mul_checked(a : Int64, b : Int64) : Int64?
      return 0_i64 if a == 0 || b == 0
      return nil if a > Int64::MAX // b
      a * b
    end

    # Push the buffered numeric/regex fields into @config/@matcher (before a run and
    # before persistence) so they reflect the edited buffers.
    private def commit_buffers : Nil
      # Int64 reads, then clamp: `buffer_error` accepts anything `to_i64?` parses, and a value
      # past Int32 read with `to_i?` fell back to the default while the row kept showing it.
      @config.concurrency = (@s_conc.to_i64? || 20_i64).clamp(1, 1000).to_i
      @config.rps = @s_rate.to_f?.try { |r| r > 0 ? r : nil }
      @config.timeout = buffered_timeout
      @config.retries = (@s_retries.to_i64? || 0_i64).clamp(0, 1000).to_i
      # Blank / unparsable / <= 0 all mean "no cap" — the same reading `--max-requests`
      # and MCP give an absent key, so clearing the field really does remove the ceiling.
      @config.max_requests = @s_max_req.to_i64?.try { |n| n > 0 ? n : nil }
      @matcher.match_regex = @s_m_regex.empty? ? nil : (Regex.new(@s_m_regex) rescue nil)
      @matcher.filter_regex = @s_f_regex.empty? ? nil : (Regex.new(@s_f_regex) rescue nil)
      # `stop_on` (issue #1240): blank / <= 0 = never, same reading as the numeric buffers. The
      # condition is compiled from the one DIM:SPEC term; a GRAMMAR error leaves it nil and is
      # named by `stop_on_error` (like an invalid regex left nil above), while a value-level typo
      # rides through on a built matcher and is named by `@matcher.spec_error`.
      @config.stop_after_matches = @s_stop_after.to_i?.try { |n| n > 0 ? n : nil }
      @matcher.stop_condition = compiled_stop_condition
      @config.request_macro = macro_spec
    end

    private def buffered_timeout : Time::Span?
      @s_timeout.to_f?.try { |t| t.finite? && t > 0 ? t.clamp(0.001, Fuzz::SessionConfig::MAX_TIMEOUT.total_seconds).seconds : nil }
    end

    # The ADVANCED card's macro rows as a spec, or nil when no steps are named (which is every
    # run that came before). A cadence or policy that does not read leaves the default here and
    # is named by `macro_error` — `commit_buffers` may fall back, `build_engine` may not.
    private def macro_spec : Gori::RequestMacro::Spec?
      steps = Gori::RequestMacro::Spec.parse_steps(@s_macro_steps)
      return nil if steps.empty?
      cadence = Gori::RequestMacro::Cadence.parse?(@s_macro_every) || Gori::RequestMacro::Cadence.request
      policy = Gori::RequestMacro::OnFailure.parse?(@s_macro_on_failure) || Gori::RequestMacro::OnFailure::Skip
      expect = @s_macro_expect.split(',').map(&.strip).reject(&.empty?)
      Gori::RequestMacro::Spec.new(steps, cadence, policy, expect)
    end

    # A macro row that is non-blank and does not read, named — the twin of `buffer_error`. Rows
    # with no steps typed are ignored on purpose (that is "no macro"), but a cadence typed beside
    # no steps is a knob that would silently do nothing, so it is named too.
    private def macro_error : String?
      steps = Gori::RequestMacro::Spec.parse_steps(@s_macro_steps)
      every = @s_macro_every.strip
      policy = @s_macro_on_failure.strip
      if steps.empty?
        stray = [] of String
        stray << "Macro cadence" unless every.empty?
        stray << "Macro must rebind" unless @s_macro_expect.strip.empty?
        stray << "Macro on failure" unless policy.empty?
        return nil if stray.empty?
        return "#{stray.join(", ")} only apply to a macro — name its steps in Macro steps, or clear them"
      end
      if !every.empty? && Gori::RequestMacro::Cadence.parse?(every).nil?
        return "invalid Macro cadence: #{every} (request, off, or a number of requests)"
      end
      if !policy.empty? && Gori::RequestMacro::OnFailure.parse?(policy).nil?
        return "invalid Macro on failure: #{policy} (skip or stop)"
      end
      nil
    end

    # The `@s_stop_on` buffer compiled to a condition matcher, or nil — split out of
    # `commit_buffers` so that method stays under the complexity ceiling. A grammar error
    # yields nil (named by `stop_on_error`), mirroring how the regex buffers nil on a bad
    # pattern; a value-level typo rides through on the built matcher to `spec_error`.
    private def compiled_stop_condition : Fuzz::Matcher?
      spec = @s_stop_on.strip
      return nil if spec.empty?
      cond = Fuzz::Matcher.new
      return Fuzz::SavedMatcher.from_json(spec).build if spec.starts_with?('{')
      Fuzz.apply_stop_term(spec, cond).nil? ? cond : nil
    rescue
      nil
    end

    # The stop-condition buffer's GRAMMAR error, or nil — the twin of `regex_error`, named for
    # the same reason: `commit_buffers` nils an uncompilable term, which would otherwise stop
    # nothing with no feedback. A value-level typo (`status:2OO`) is not caught here; it rides a
    # built condition and is named by `@matcher.spec_error` with every other dimension.
    private def stop_on_error : String?
      spec = @s_stop_on.strip
      return nil if spec.empty?
      if spec.starts_with?('{')
        return compiled_stop_condition ? nil : "invalid stop condition JSON"
      end
      Fuzz.apply_stop_term(spec, Fuzz::Matcher.new)
    end

    private def sync_buffers : Nil
      @s_conc = @config.concurrency.to_s
      @s_rate = @config.rps.try(&.to_s) || ""
      @s_timeout = @config.timeout.try { |t| t.total_seconds % 1 == 0 ? t.to_i.to_s : t.total_seconds.to_s } || ""
      @s_retries = @config.retries.to_s
      @s_max_req = @config.max_requests.try(&.to_s) || ""
      @s_m_regex = @matcher.match_regex.try(&.source) || ""
      @s_f_regex = @matcher.filter_regex.try(&.source) || ""
      # `@s_stop_on` is a raw-text buffer restored by `apply_config_json` (like `@s_grpc_fields`),
      # so only the numeric match count is mirrored back from `@config` here.
      @s_stop_after = @config.stop_after_matches.try(&.to_s) || ""
    end

    # A message when a non-empty regex buffer failed to compile (commit_buffers nils
    # it, which would otherwise match everything with no feedback), else nil.
    private def regex_error : String?
      return "invalid match regex: #{@s_m_regex}" if !@s_m_regex.empty? && @matcher.match_regex.nil?
      return "invalid filter regex: #{@s_f_regex}" if !@s_f_regex.empty? && @matcher.filter_regex.nil?
      nil
    end

    # The first Advanced numeric buffer that is non-blank and does not parse, named — the
    # twin of `regex_error`. `commit_buffers` deliberately reads a blank as "default / off",
    # and that is the ONLY silent fallback it may keep: text that is not a number is a typo,
    # and the row kept displaying it while the run used something else.
    private def buffer_error : String?
      number_buffers.each do |(key, name, buf)|
        next if number_reads?(key, buf)
        v = buf.strip
        form = key == "stop_after_matches" && v.to_i64? ? "0 to #{Int32::MAX}; blank or 0 = off" : Fuzz::SessionConfig::NUMBER_KNOBS[key]
        return "invalid #{name}: #{v} (#{form})"
      end
      nil
    end

    # The Advanced card's number rows: the saved row's key, the row's name, its text.
    private def number_buffers
      {
        {"concurrency", "Concurrency", @s_conc}, {"rps", "Rate", @s_rate},
        {"timeout_s", "Timeout", @s_timeout}, {"retries", "Retries", @s_retries},
        {"max_requests", "Max requests", @s_max_req},
        {"stop_after_matches", "Stop after N hits", @s_stop_after},
      }
    end

    # "Stop after N hits" parses as a number but still ran as "never stop" when it was negative
    # or past Int32 (`commit_buffers` reads it with `to_i?`), a value the CLI's
    # `--stop-after-matches` and MCP's `stop_on.after_matches` both refuse. 0 stays "off", the
    # reading Max requests gives it.
    private def number_reads?(key : String, buf : String) : Bool
      v = buf.strip
      return true if v.empty?
      case key
      when "rps", "timeout_s"   then !!v.to_f?.try(&.finite?)
      when "stop_after_matches" then !!v.to_i64?.try { |n| 0_i64 <= n <= Int32::MAX }
      else                           !v.to_i64?.nil?
      end
    end

    # Why the restored row cannot run as stored: options it cannot read, or a top-level knob
    # it could not apply (`Fuzz::SessionConfig#unread`).
    private def saved_session_error : String?
      @session_options_error || Fuzz::SessionConfig.unread_error(@session_unread)
    end

    # --- engine assembly -----------------------------------------------------
    # Build an engine ready to run, or {nil, error}. `scope` becomes the interactive
    # `Gori::Outbound` decision the sender dials through: no up-front allowlist gate (the
    # operator typed this target), but Sandbox mode and explicit EXCLUDE rules hard-block
    # every send — the same protection Discover already applies per-request.
    # `overrides` is the project's hostname overrides — `FuzzerController#fuzz_run` passes
    # `session.host_overrides`, so a Fuzzer sweep dials through the same override table the
    # proxy path uses (`Proxy::Upstream.dial`). It still DEFAULTS to nil for the specs and any
    # caller with no project to load one from, not because the tab skips them.
    def build_engine(verify : Bool, scope : Gori::Scope,
                     overrides : Gori::HostOverrides? = nil,
                     project : Gori::Store? = nil) : {Fuzz::Engine?, String?}
      if err = saved_session_error
        return {nil, err}
      end
      sync_host_to_target_once # ^R from the target field never passes `set_focus`
      commit_buffers
      if err = regex_error
        return {nil, err} # don't silently run match-everything on a bad pattern
      end
      # A numeric field the commit above fell back from (`Timeout 1.5` → no timeout,
      # `Concurrency 50x` → 20) kept SHOWING the typed text while the run used the default.
      if err = buffer_error
        return {nil, err}
      end
      # A `stop_on` term with a bad dimension or an uncompilable regex — named before the run so
      # the condition is not silently dropped (its value-level typos are caught by spec_error).
      if err = stop_on_error
        return {nil, err}
      end
      # A macro row that does not read (a cadence of `sometimes`) — named, not applied as the
      # default, which would run a per-request macro the operator did not ask for.
      if err = macro_error
        return {nil, err}
      end
      # A status/size/… spec that can never fire (`2OO`, `>1O0`) ran the whole sweep as
      # `N sent · 0 hit`, byte-identical to "nothing there" — the CLI and MCP refuse the same
      # typo up front through this one validator. See `Fuzz::Matcher#spec_error`.
      if err = @matcher.spec_error
        return {nil, err}
      end
      # `wire_text`, NOT `text` — the same distinction the Repeater's send path draws
      # (`RepeaterView#expanded_editor_bytes`) and for the same reason. `text` is the LF
      # projection: it flattens every CRLF the capture carried, and since `ContentLength.sync`
      # then resyncs the header DOWN to the shortened body, a captured request goes out one
      # byte shorter per line with nothing erroring and nothing warning. A 0x0D 0x0A inside a
      # BODY is data — a CL/TE desync probe, a multipart delimiter, part content, a
      # CRLF-injection test — never a line ending the fuzzer may re-encode, and a sweep whose
      # baseline is not the captured request produces results that mean nothing.
      # `Plan.build`'s `Env.expand_wire` still promotes the HEAD to CRLF, and it is idempotent
      # on a head that already carries CRLF (`Env.normalize_crlf` only inserts a CR before an
      # LF that has none), so a wire-form template changes nothing downstream.
      @matcher.extractors = extractors
      options = Fuzz::PlanOptions.new(plan_template, evidence: @evidence,
        target: @target, http2: @http2, http3: @http3, # never both true: each toggle clears the other
        sources: @sets.map { |s| build_source(s) }, config: @config, matcher: @matcher,
        grpc_fields: grpc_field_specs,
        verify: verify, sni: sni_override, overrides: overrides, env_vars: operator_env_vars,
        evidence_literals: captured_bind_names,
        project: project) # the one a Project set reads (#1352)
      options = @session_options.try(&.apply(options)) || options
      @payload_reports = [] of Gori::PayloadFrom::Report # a failed build must not leave the last run's
      @macro_info = nil                                  # …nor its macro
      plan = Fuzz::Plan.build(options, Gori::Outbound.interactive(scope))
      @payload_reports = plan.payload_reports
      @macro_info = plan.request_macro_info
      @pending_template = plan.template # committed to @run_template in begin_run (see result_request)
      # Freeze the CL knobs + retention policy the same way: the reconstruction in
      # `result_request` has to reproduce what THIS run's generator did, and its note has to
      # name the retention THIS run used — not what the CONFIG pane says after a post-run edit.
      # Off the PLAN's copy: a verbatim session turns auto Content-Length off on the run's
      # config only (`Plan.build` snapshots it), so `@config` would name the wrong framing.
      @pending_policy = {plan.config.update_content_length?, true,
                         plan.matcher.keep_bodies}
      @pending_auto_encode = plan.auto_encode
      # The generator's OWN answer, not `@config.reframe_grpc?`: the knob is only half of it —
      # `Generator` also requires a template `GrpcVerdict.reframable_template?` accepts, and a
      # reconstruction that reframed where the run did not would be wrong in the other direction.
      @pending_reframe_grpc = plan.generator.reframe_grpc?
      # The composite the generator spliced through, so `result_request` can reproduce a
      # non-retained row instead of splicing a typed payload into a template that has no
      # position for it. nil for every run that named no field, which is every run there was.
      @pending_grpc_fields = plan.grpc_fields
      @pending_websocket = plan.websocket?
      @pending_labels = run_labels(plan.engine.label, plan.config, plan.matcher)
        .copy_with(verbatim: options.verbatim?)
      # The template declares a Content-Length that disagrees with its own body BEFORE any
      # payload is substituted — so the auto-resync is about to rewrite framing the operator
      # authored deliberately, on every variation, and the sweep would report a clean
      # CL-desync run that never put a CL desync on the wire. `gori run fuzz` says this once
      # up front and names `--verbatim`; this is the same fact pointed at the toggle.
      @cl_rewrite = plan.rewrites_content_length?
      @cl_rewrite_rev = @editor.edits
      # The other framing fact, and the one that costs a whole run when it goes unsaid: the
      # template has a body nothing frames, so the origin reads it as zero-length.
      @unframed_body = plan.unframed_body?
      @unframed_body_rev = @editor.edits
      @chunked_note = plan.chunked_note
      # Payload sets this mode will never draw from (see `Fuzz::Plan#unused_payload_sets`).
      # NOT revision-scoped the way the two framing facts above are, and it cannot be: it turns
      # on the SET LIST and the MODE, and neither has an edit counter — `@editor.edits` tracks
      # the template buffer only, so guarding on it would retract the claim when the operator
      # types in the template and keep it when they change the very rows it is about. Instead
      # it is written on EVERY `build_engine` (0 included, below), so it only ever describes
      # the plan just built — which is the tick the run-start line reads it on.
      @unused_sets = plan.unused_payload_sets
      {plan.engine, nil}
    rescue ex : Fuzz::PlanError
      {nil, fuzz_plan_error(ex)}
      # `Fuzz::ChainError`, `Fuzz::WsError` and `Fuzz::GrpcFieldError` are all `Gori::Error`,
      # and the builder writes their sentence ITSELF precisely because it reads the same on
      # every surface (see their class comments). The bare `rescue` below was prefixing them
      # with "config error:" — a phrase that names the wrong thing for "the schema does not
      # declare field 9" — so they get their own arm and their own words.
    rescue ex : Gori::Error
      {nil, ex.message || "the run could not be built"}
    rescue ex
      {nil, "config error: #{ex.message}"}
    end

    # The ADVANCED card's "gRPC field(s)" row, parsed.
    #
    # Comma-separated. A `¦chain` on one of these must separate its steps with `|` or `>`
    # rather than `,` — `Decoder::SEPARATORS` treats all three as equivalent, so nothing is
    # lost, and the comma is what separates FIELDS on this row.
    private def grpc_field_specs : Array(String)
      raw = @s_grpc_fields.strip
      if raw.starts_with?('[')
        JSON.parse(raw).as_a.map(&.as_s)
      else
        raw.split(',').map(&.strip).reject(&.empty?)
      end
    rescue JSON::ParseException | TypeCastError
      raise Gori::Error.new("invalid gRPC fields JSON — use an array of field strings")
    end

    private def plan_template : String
      @evidence_override.nil? ? evidence_template : @editor.wire_text
    end

    # The template bytes handed to `Plan.build`, with ONE editor-owed fixup applied for an
    # EVIDENCE session.
    #
    # `Fuzz::PlanOptions#evidence?` turns off two draft-time passes at once, and only one of
    # them is right for a tab that has an editor in it:
    #
    #   * the unresolved-`$KEY` refusal and `$KEY` SUBSTITUTION — off, and that is the whole
    #     point. A capture's `$filter`/`$top`/`$where`/`$IFS`/`$user.name` are bytes the
    #     origin sent, not variables anybody typed. With them on, a captured OData request
    #     was refused outright, and the refusal's own remedy ("set the variable") rewrote the
    #     PARAMETER NAMES on the wire (`?PWNED=aa&99=10`) while the TEMPLATE pane still read
    #     `$filter=§…§` and the screen said `6 hits / 6 sent`.
    #   * the head's LF→CRLF promotion — which `expand_wire` did, and which this editor still
    #     OWES the wire. `TextArea#insert_newline` gives a line the user typed `DEFAULT_EOL`
    #     ("\n") and documents `expand_wire` as what promotes it back; without that, adding
    #     one header to a seeded capture would put a bare LF in the head — itself a
    #     front-end/back-end desync primitive, i.e. a different test than the one on screen.
    #     So the view runs the head-only normalization itself. It is idempotent on a head
    #     that already carries CRLF (`Env.normalize_crlf` only inserts a CR before an LF that
    #     has none), the body is copied through byte-for-byte, and no `$` is touched.
    #
    # Provenance is about where the bytes CAME FROM, so an operator edit does not clear it:
    # ^A/^K only insert §/¦ within a line (`remark_keeping_eols` keeps every terminator), and
    # dropping evidence on the first keystroke would put the substitution back on the most
    # common workflow there is — seed a capture, tweak a header, mark, run.
    #
    # The one thing given up: an IMPORTED flow whose head is bare-LF terminated is promoted
    # here rather than replayed. gori's proxy refuses to capture such a head at all (P7), so
    # it is not reachable through the proxy; `gori run repeater --verbatim` is the byte-exact
    # route for one.
    # Record the `$NAME`s the just-seeded template arrived with, and tell the editor which of
    # them it must not paint (or tooltip) as resolvable. Called from every loader AFTER both
    # the text and `@evidence` are set — the baseline has to describe the bytes gori was
    # handed, and the editor's answer has to match the provenance those bytes carry.
    private def seed_env_baseline(wire : String = @editor.wire_text) : Nil
      @evidence_env_seed = wire
      @evidence_env_rev = Env.highlight_rev
      # BARE names in the ENV namespace for the baseline (it subtracts from a bare-keyed
      # table), the SEED BYTES for the editor (it paints what the grammar spells — a qualified
      # `ENV.id` namespaced, a bare `id` otherwise — and re-derives its own set from them).
      # See `RepeaterView#adopt_evidence_env_seed`, whose pair this mirrors, for why the
      # bytes and not the two derived sets: the operator can flip `env.syntax` mid-session, and a
      # set computed at seed time then answers the wrong grammar's question.
      @evidence_env_names = derive_evidence_env_names(wire)
      @editor.env_literal_source = @evidence ? wire : nil
    end

    private def derive_evidence_env_names(wire : String) : Set(String)
      Env.token_names(wire, ns: Env::Namespace::Env).to_set
    end

    # The baseline, re-derived from the seed bytes when the grammar has moved since. Read through
    # this and never off the ivar: its consumer is on the RUN path, where being one grammar behind
    # means fuzzing a request whose captured `$id` was replaced by a project value.
    private def evidence_env_names : Set(String)
      rev = Env.highlight_rev
      if @evidence_env_rev != rev
        @evidence_env_rev = rev
        @evidence_env_names = derive_evidence_env_names(@evidence_env_seed)
      end
      @evidence_env_names
    end

    # The `$KEY` table THIS template may substitute from, or nil to substitute nothing.
    #
    # nil only for a draft, where `Plan.build` expands the full table itself. For an evidence
    # session it is every registered name EXCEPT the ones the seed arrived with: a `$TOKEN`
    # the operator adds to a captured template is a variable reference they typed, while the
    # capture's own `$filter`/`$top`/`$where` are origin bytes and stay literal for the life
    # of the session. Same rule, same wording as `RepeaterView#operator_env_vars` — the two
    # tabs hold the same bytes for the same flow and must not answer this differently.
    private def operator_env_vars : Hash(String, String)?
      return nil unless @evidence
      Env.vars_without(evidence_env_names)
    end

    # `operator_env_vars`' counterpart for `$BIND` and `$GEN` (`Fuzz::PlanOptions#evidence_literals`).
    private def captured_bind_names : Set(String)?
      Env.literal_keys(@evidence_env_seed) if @typed_binds
    end

    private def evidence_template : String
      text = @editor.wire_text
      return text unless @evidence
      bytes = text.to_slice
      boundary = Env.head_body_boundary(bytes)
      head = Env.normalize_crlf(bytes[0...boundary])
      return String.new(head) if boundary >= bytes.size
      body = bytes[boundary..]
      buf = IO::Memory.new(head.size + body.size)
      buf.write(head)
      buf.write(body)
      String.new(buf.to_slice)
    end

    # The Fuzzer tab's wording for a plan this view's state can't produce. The builder
    # reports the machine-readable `reason`; the hint (and the hotkeys it names) is ours.
    private def fuzz_plan_error(ex : Fuzz::PlanError) : String
      # The HTTP/3 refusal reuses BadTarget, whose sentence would send the operator to the URL
      # syntax; it is asked first.
      if why = ex.http3_refusal
        return Fmt.h3_refusal(why)
      end
      case ex.reason
      in Fuzz::PlanError::Reason::NoPositions
        if names = ex.missing_params
          "no parameter named #{names.map(&.inspect).join(", ")} in the request — #{mark_help}"
        else
          "mark a position first — #{mark_help}"
        end
      in Fuzz::PlanError::Reason::NoTarget, Fuzz::PlanError::Reason::BadTarget
        "invalid target — use scheme://host[:port]/path"
      in Fuzz::PlanError::Reason::NoPayloads
        if empty = ex.detail
          "nothing to send: #{empty}"
        else
          "add a payload set — ^O config · + Add set"
        end
      in Fuzz::PlanError::Reason::UnresolvedEnv
        Tui.unresolved_env_status(ex.detail)
      in Fuzz::PlanError::Reason::BadRaceCount
        if needed = ex.detail
          "a group needs #{needed} requests, over Max requests — raise it or lower Together (^O config)"
        else
          "Together needs at least 2 requests, or off (^O config)"
        end
      in Fuzz::PlanError::Reason::TlsPreset
        # The ORDINARY path here, unlike the Repeater's `␣Pt` (which cycles known names and so
        # cannot produce one): the advanced card's TLS fingerprint row is a TEXT field, so a
        # typo reaches this branch on the operator's first run. `ex.message` already names
        # every preset that does exist.
        ex.message || "unknown TLS fingerprint preset"
      end
    end

    # True when the LAST plan built off this exact template buffer was going to recompute a
    # Content-Length the operator wrote by hand. Scoped to `@editor.edits` so a template
    # edit retracts the claim rather than leaving a stale one on screen.
    def rewrites_content_length? : Bool
      @cl_rewrite && @editor.edits == @cl_rewrite_rev
    end

    # `gori run fuzz`'s sentence for the same fact, with this surface's remedy in place of
    # `--verbatim`. A constant so the controller's run-start line and any future consumer
    # cannot drift from each other about what the run is doing.
    CL_REWRITE_NOTE = "the template's Content-Length disagrees with its own body and is " \
                      "being recomputed on every request — turn off ^O ▸ Advanced ▸ " \
                      "Auto Content-Length to send it as written"

    # True when the LAST plan built off this exact template buffer was going to put a body on
    # the wire that nothing frames. Revision-scoped like `rewrites_content_length?` above, so
    # typing the missing header retracts the claim instead of leaving a stale warning on screen.
    def unframed_body? : Bool
      @unframed_body && @editor.edits == @unframed_body_rev
    end

    # `Fuzz::Plan#chunked_note`, for the template buffer the last plan was built off.
    def chunked_note : String?
      @chunked_note if @editor.edits == @unframed_body_rev
    end

    # `gori run fuzz`'s warning for an unframed body, with this surface's remedy. The remedy points
    # the OPPOSITE way to `CL_REWRITE_NOTE`'s — turn the toggle ON — so the two never share a
    # sentence, and a run that somehow reported both would read as the contradiction it is.
    UNFRAMED_BODY_NOTE = "the template has a body but declares neither Content-Length nor " \
                         "chunked Transfer-Encoding, and Auto Content-Length is off — the " \
                         "origin will read a zero-length body. Turn on ^O ▸ Advanced ▸ " \
                         "Auto Content-Length, or declare the header yourself"

    # How many payload-set rows the LAST built plan will never draw from, and this surface's
    # sentence for it. `gori run fuzz` and MCP say the same fact with their own remedies; here
    # the remedy is the CONFIG pane's own mode row, because that is what the operator would
    # reach for. 0 on every ordinary run, so the run-start line is unchanged for them.
    def unused_payload_sets : Int32
      @unused_sets
    end

    # What each Project set read for the plan just built (#1352): flows and values counted, the
    # sensitive-value policy, what cut it short. Empty for a run with none. Never a value.
    def payload_reports : Array(Gori::PayloadFrom::Report)
      @payload_reports
    end

    # What the request-time macro does to the run just built (#1350): the steps, the cadence, and
    # the parallelism it leaves. nil for a run with none. Read by the controller for the run-start
    # line, the way `payload_reports` and `unused_sets_note` are.
    def macro_info : Gori::RequestMacro::Info?
      @macro_info
    end

    # The sentence, built rather than a constant: unlike `CL_REWRITE_NOTE` the count and the
    # mode are both in it, and the remedy differs by mode — too many sets under Sniper wants a
    # different mode, while too many under Pitchfork wants another marked position.
    def unused_sets_note : String
      n = @unused_sets
      remedy =
        if @config.mode.per_position?
          "#{@config.mode.label} draws set k for position k and this template marks " \
          "#{position_count} — mark another position in Template or remove the extra set"
        else
          "#{@config.mode.label} uses ONE shared set — switch ^O ▸ Mode to pitchfork " \
          "(lockstep) or clusterbomb (every combination) to use them all"
        end
      "#{n} payload set#{n == 1 ? "" : "s"} will not be used: #{remedy}"
    end

    # Whether the run targets HTTP/2 — for Probe's synthetic RepeaterRecord (see
    # FuzzerController#probe_scan_fuzz_result), which needs to know the protocol
    # the same way RepeaterView#http2? already exposes it.
    def http2? : Bool
      @http2
    end

    def target_origin : String
      scheme, host, port = Repeater::FlowRequest.parse_target(Env.expand(@target))
      # Bracketed, or `parse_target` cannot read an IPv6 address back.
      host = "[#{host}]" if host.includes?(':')
      # Resolved here, and a Repeater tab opened on a result expands it as a TARGET.
      "#{scheme}://#{Env.literal_url(host)}:#{port}"
    end

    # Transport context frozen with the result set. The session editor may have changed since
    # the run (and a loaded historical run intentionally does not overwrite it), so actions on
    # a selected result must never read the live target/protocol fields.
    def result_target_origin : String
      @run_target.empty? ? target_origin : @run_target
    end

    def result_http2? : Bool
      @run_http2
    end

    def result_http3? : Bool
      @run_http3
    end

    def result_sni : String?
      @run_sni
    end

    def result_websocket? : Bool
      @run_websocket
    end

    # The run sent its header names in the case the operator wrote, HTTP/2 and HTTP/3 included.
    # False for a reopened run, which does not store it.
    def result_verbatim? : Bool
      @run_verbatim
    end

    # When the row's request went out. A saved run stores no time per row, so its rows answer
    # with the start of their run.
    def result_sent_at(r : Fuzz::Result) : Time
      Time.unix_ms((r.sent_at_us || @run_started_at) // 1000)
    end

    # The History flow each row on screen was already written to, by index. A NEW hash with every
    # set of results, so whoever still holds the old one never answers for a row of the new.
    getter filed_flows : Hash(Int64, Int64)

    def result_tls_preset : String?
      @run_tls_preset
    end

    private def build_source(s : SetSpec) : Fuzz::PayloadSource
      s.build_source
    end

    # --- results pane navigation --------------------------------------------
    def results_move(d : Int32) : Nil
      view = sorted_results
      return if view.empty?
      @sel = (@sel + d).clamp(0, view.size - 1)
    end

    # The selected sorted-view row index (mouse dispatch: select-first, then open).
    def results_selected_index : Int32
      @sel
    end

    # The PgUp/PgDn step: the result rows the last frame drew, minus two of overlap.
    def results_page_rows : Int32
      {@results_last_h - 2, 1}.max
    end

    # Mouse: select a row without opening its detail (clamped to the live view).
    def select_result_row(idx : Int32) : Nil
      view = sorted_results
      return if view.empty?
      @sel = idx.clamp(0, view.size - 1)
    end

    def cycle_sort : String
      # Grouped, the list is clusters and `o` orders THEM: rare first (the odd answers), then
      # the largest, then by first appearance.
      if @grouped
        @group_order = Fuzz::Clusters::Order.from_value((@group_order.value + 1) % Fuzz::Clusters::Order.values.size)
        @sel = 0
        return "cluster order: #{@group_order.label}"
      end
      order = [:index, :status, :length, :words, :time]
      i = order.index(@sort) || 0
      # Following a resting cursor's row left the list scrolled to wherever that row sorted, with
      # the new top row off the screen.
      held = cursor_resting? ? nil : selected_result
      @sort = order[(i + 1) % order.size]
      reselect(held)
      "sort: #{sort_label}"
    end

    # The `o` chip on the RESULTS border: the sort column, or the cluster order while grouped.
    # One spelling for the draw and the hit-test.
    private def sort_chip : String
      @grouped ? @group_order.label : sort_label
    end

    # The sort column as the chip and the toast spell it: length and time are largest first.
    private def sort_label : String
      @sort.in?(:length, :time) ? "#{@sort}↓" : @sort.to_s
    end

    getter? grouped : Bool

    # The run's response-shape clusters (#1351) — whole-run, whatever the window holds.
    getter clusters : Fuzz::Clusters

    def toggle_grouped : String
      @grouped = !@grouped
      @sel = 0
      @scroll = 0
      return "showing every result" unless @grouped
      n = @clusters.size
      # `{space:fuzz.sort}`, never a bare `o`: the sort is menu-only in the Fuzzer. The
      # controller expands the token through the registry.
      "grouped by response shape · #{Gori.plural(n, "cluster")}#{overflow_chip} · ←/→ fold · {space:fuzz.sort} order"
    end

    # The grouped line under the cursor, nil when the list is not grouped.
    def selected_group_line : GroupLine?
      return nil unless @grouped
      sorted_results # the lines are built with the view
      @group_lines[@sel]?
    end

    # → / ← on a grouped list: expand the selected cluster, or fold it back to its header.
    # Folding from a member lands the cursor on that cluster's header. True when it acted.
    def fold_group(expand : Bool) : Bool
      return false unless line = selected_group_line
      id = line.cluster.id
      changed = expand ? @expanded.add?(id) : @expanded.delete(id)
      return false unless changed
      @expanded_rev += 1
      view = sorted_results
      at = (0...view.size).find { |i| (g = @group_lines[i]?) && g.header && g.cluster.id == id }
      @sel = at || 0
      true
    end

    # Empty the results: the window, the clusters and the run counters.
    private def reset_results : Nil
      @filed_flows = {} of Int64 => Int64
      @opened = nil
      @result_window.clear
      reset_clusters
      @run_result_count = 0_i64
      @run_matched_count = 0_i64
      @run_error_count = 0_i64
      @run_failed_count = 0_i64
    end

    # The {pane, index}-keyed detail caches and the Array `@detail_read` is pointed at, together.
    private def drop_detail_caches : Nil
      @detail_lines_cache = nil
      @detail_source_lines = nil
      @detail_lines_key = nil
      @detail_styled_cache = nil
      @detail_styled_key = nil
    end

    private def reset_clusters(clusters : Fuzz::Clusters = Fuzz::Clusters.new) : Nil
      @clusters = clusters
      @expanded.clear
      @expanded_rev += 1
    end

    def matched_only? : Bool
      @matched_only
    end

    def dist_shown? : Bool
      @show_dist
    end

    def toggle_matched_only : String
      held = @grouped ? nil : selected_result
      @matched_only = !@matched_only
      @sel = 0
      reselect(held)
      @matched_only ? "showing matched only" : "showing all results"
    end

    def open_detail : Nil
      return unless row = sorted_results[@sel]?
      @opened = nil # `outside_window?` below asks the window, not the row opened before
      @opened = OpenedRow.new(row, @result_window.projected?(row.index), outside_window?(row))
      @focus = :detail
      @detail_pane = :response
      @detail_read.reset
      @detail_read.search_hl = payload_needle
      decode_detail # parse the decoded-protocol panes for the row we're opening
    end

    # Open the next or previous row without leaving the detail, on the pane being read when
    # the new row has it. Comparing two answers was esc, a move and ↵ for each one. nil at
    # either end of the list.
    def detail_step_result(d : Int32) : String?
      return nil unless @focus == :detail
      before = @sel
      # An opened row the window let go of left the cursor on the one that took its place: that
      # is the next row.
      gone = opened_row.try { |row| !cursor_on?(row.result) }
      results_move(d) unless gone && d > 0
      return nil if @sel == before && !(gone && d > 0)
      pane = @detail_pane
      open_detail
      @detail_pane = pane if detail_panes.includes?(pane)
      "result #{@sel + 1} of #{sorted_results.size}"
    end

    # Whether the cursor is still on the line `row` was opened from. A cluster's header shows
    # whichever of its members the window holds, so there it is the cluster that counts.
    private def cursor_on?(row : Fuzz::Result) : Bool
      return false unless here = sorted_results[@sel]?
      return true if here.index == row.index
      line = @grouped ? @group_lines[@sel]? : nil
      !!line && line.header && line.cluster.id == Fuzz::Clusters.key(row)[0]
    end

    # The opened row's own payload, banded in its request and response the way a ^F match is:
    # whether it came back, and where, is the first thing a reflection sweep is read for.
    # "" for a payload too short to mean anything as a match, or one that spans lines.
    private def payload_needle : String
      return "" unless r = selected_result
      payload = r.position.try { |i| r.payloads[i]? } || r.payloads.first?
      return "" unless payload && payload.valid_encoding? && payload.bytesize >= Fuzz::Shape::MIN_NEEDLE
      payload.includes?('\n') ? "" : payload
    end

    def detail_cursor_at_top? : Bool
      @detail_read.at_top?
    end

    def detail_move(dr : Int32, dc : Int32, selecting : Bool = false) : Nil
      return unless detail_navigable?
      sync_detail_source
      @detail_read.move(dr, dc, selecting: selecting)
    end

    def detail_scroll_view(step : Int32) : Nil
      return unless detail_navigable?
      sync_detail_source
      @detail_read.scroll_view(step)
    end

    # Home / End / PgUp / PgDn, ⇧ extending — the shared `ReadPane` set. False when the key
    # was not one of them, so the controller can go on matching. This pane was the last
    # `ReadPane` consumer in the tree without it (`fuzzer` was the only tab controller with
    # neither this nor a `body_scroll`), which left those four keys dead here alone.
    def detail_motion_key(ev : Termisu::Event::Key) : Bool
      return false unless detail_navigable?
      sync_detail_source
      @detail_read.motion_key(ev)
    end

    def detail_plain_lines : Array(String)
      r = selected_result
      return [] of String unless r
      detail_lines(r)
    end

    def detail_copy_text : String
      sync_detail_source
      expand_jwt_previews(@detail_read.copy_text)
    end

    # As `HistoryView#expand_jwt_previews`: a cut token is for the eye only.
    private def expand_jwt_previews(text : String) : String
      @detail_pane == :jwt ? Fmt.expand_tokens(text, @d_jwts.map(&.token)) : text
    end

    # --- ^G/^F over the RESULT detail ---------------------------------------
    # Every one re-sources first, for the reason `sync_detail_source` gives: a live re-sort can
    # move the open row out from under a stale source, and a hit list computed against the old
    # text would jump the caret to a line the pane is not showing.

    # `n` is 1-based (what the gutter prints); `ReadPane` indexes from 0.
    def goto_detail_line(n : Int32, cx : Int32 = 0) : Nil
      sync_detail_source
      @detail_read.goto_line(n - 1, cx)
    end

    # Searches the CURRENTLY-SHOWN sub-pane (REQUEST / RESPONSE / a decoded pane), because
    # that is the text `detail_lines` is memoized on and the only one the caret can reach.
    # Switching sub-panes with an open prompt re-runs this through `search_recompute`.
    def detail_search_lines(query : String) : Array(Int32)
      sync_detail_source
      @detail_read.search_lines(query)
    end

    def detail_search_hits(query : String) : Array({Int32, Int32})
      sync_detail_source
      @detail_read.search_hits(query)
    end

    def detail_search_hl=(q : String) : Nil
      # A closed ^F prompt hands back "": the row's payload takes the band again.
      @detail_read.search_hl = q.empty? ? payload_needle : q
    end

    # --- ^G/^F over the TEMPLATE editor -------------------------------------
    # The Repeater's request half spelled these first (`repeater_view/search.cr`); the two
    # panes are the same `TextArea` holding the same captured request, so they answer the same
    # way. No hex arm here — the Fuzzer template has no hex mode to go stale behind.

    def goto_template_line(n : Int32, cx : Int32 = 0) : Nil
      @editor.goto_line(n, cx)
    end

    def template_search_lines(query : String) : Array(Int32)
      @editor.search_lines(query)
    end

    def template_search_hits(query : String) : Array({Int32, Int32})
      @editor.search_hits(query)
    end

    def template_match_count(query : String) : Int32
      @editor.match_count(query)
    end

    # Find & replace over the template. Dirties the tab like any other edit, so the run's
    # persisted template matches what the pane shows.
    def template_replace_matches(query : String, replacement : String) : Int32
      n = @editor.replace_matches(query, replacement)
      @dirty = true if n > 0
      n
    end

    def template_search_hl=(q : String) : Nil
      @editor.search_hl = q
    end

    def detail_copy_all_text : String
      expand_jwt_previews(detail_plain_lines.join("\n"))
    end

    # Point the detail pane at the OPEN result's lines. Cheap and idempotent — `detail_lines`
    # is memoized on {pane, row} — so every gesture can call it and none can act on a pane
    # sourced from a row the list has since re-sorted away underneath it. That re-source is
    # also what keeps the old hand-rolled `cy` clamp honest: while a run streams, a live
    # re-sort can swap the fixed `@sel` onto a SHORTER result, and `ReadPane` clamps the caret
    # against the text it is pointed at.
    #
    # A stale cache hit cannot survive that swap, because the memo key holds `r.index` and
    # `Fuzz::Result#index` is the run's request ORDINAL — `Generator#emit` hands out `idx` once
    # per emitted job, so no two rows of one run share it. Indices DO restart at 0 on the next
    # run, and `begin_run` drops the cache for exactly that.
    private def sync_detail_source : Nil
      lines = detail_plain_lines
      prev = @detail_source_lines
      # IDENTITY, not equality: `detail_lines` hands back the very same Array while its
      # {pane, row} key holds, and `ReadPane#source` drops the wrap memo — so comparing by
      # value here would re-wrap the visible window on every keystroke over a body that can
      # reach multiple MiB, which is exactly what the memo exists to prevent.
      @detail_read.source(lines) unless prev && lines.same?(prev)
      @detail_source_lines = lines
    end

    # --- mouse over the RESULT detail ---------------------------------------
    # This pane paints a selection band, grows it on ⇧arrows and copies it with `y`, and the
    # POINTER was the one way in that did nothing at all: the controller's drag and
    # double-click arms both bailed unless the focused pane was the template, and its click arm
    # had no `:detail` branch, so a click focused the card and left the caret where it was.
    # Compare the History drill-in, which has had all four (chips, caret, drag, word) since it
    # grew a read cursor. The hit test itself is `ReadPane`'s now — it owns the wrap layout and
    # the gutter, and a second inverse here would drift from the caret the click lands on.

    # The card `render_bottom` hands `render_detail`, so every gesture inverts against exactly
    # the rect that was drawn. nil unless the detail is what is actually on screen there.
    private def detail_card_rect(rect : Rect) : Rect?
      return nil unless @focus == :detail
      _, _, bottom = stack_rects(rect)
      bottom.h > 0 ? bottom : nil
    end

    # The detail card's interior, or nil when there is nothing to hit-test. The gutter width is
    # no longer computed here: `ReadPane` derives it from the size it was sourced with, and two
    # derivations of it would be two answers about where the text column starts.
    private def detail_hit_geometry(rect : Rect) : Rect?
      return nil unless detail_navigable?
      card = detail_card_rect(rect)
      return nil unless card
      sync_detail_source
      return nil if @detail_read.empty?
      inner = card.inset(1, 1)
      inner.empty? ? nil : inner
    end

    def detail_click_to_cursor(rect : Rect, mx : Int32, my : Int32, selecting : Bool = false) : Nil
      inner = detail_hit_geometry(rect) || return
      @detail_read.click(inner, mx, my, selecting)
    end

    def detail_select_word(rect : Rect, mx : Int32, my : Int32) : Bool
      inner = detail_hit_geometry(rect) || return false
      @detail_read.select_word(inner, mx, my)
    end

    # The pane chip under (mx, my) on the detail card's TOP BORDER, or nil. Inverts
    # `render_detail_chips` — same start column, same `" label "` padding, same +1 gap, same
    # right-edge break — so the strip the card draws is the strip a click can reach. The
    # History detail's chips have been clickable via `detail_pane_at`; these were drawn only.
    def detail_chip_at(rect : Rect, mx : Int32, my : Int32) : Symbol?
      card = detail_card_rect(rect)
      return nil unless card && my == card.y
      x = card.x + 14
      detail_panes.each do |pane|
        label = " #{detail_pane_label(pane)} "
        break if x + label.size >= card.right - 1
        return pane if mx >= x && mx < x + label.size
        x += label.size + 1
      end
      nil
    end

    # Show `pane` in the detail card (a chip click), no-op for a pane this result has no
    # section for. Routes through `detail_step_pane`'s reset so the scroll, the h-scroll, the
    # caret and both line caches are dropped together, exactly as ←/→ does. Named `show_` not
    # `set_`: it is a navigation action with side effects, not a writer for `@detail_pane`.
    #
    # The already-showing case has to bail BEFORE that, because a zero delta is not a no-op in
    # `detail_step_pane` — its range guard passes, it re-assigns the same pane and runs the whole
    # reset. Clicking the chip you are already on would then silently throw away your scroll
    # position and your selection, which is the opposite of what re-clicking a tab means.
    def show_detail_pane(pane : Symbol) : Nil
      return if pane == @detail_pane
      panes = detail_panes
      i = panes.index(pane)
      return unless i
      detail_step_pane(i - (panes.index(@detail_pane) || 0))
    end

    # ←/→ in the RESULT detail: step through the pane chain (request → response →
    # whichever decoded-protocol panes the row carries), clamped — no wrap, so ← past
    # the first / → past the last is a no-op (esc leaves the detail).
    def detail_step_pane(dir : Int32) : Nil
      panes = detail_panes
      i = (panes.index(@detail_pane) || 0) + dir
      return if i < 0 || i >= panes.size
      @detail_pane = panes[i]
      @detail_read.reset
      drop_detail_caches
    end

    # Parse the OPEN result's request/response into the optional protocol panes
    # (SAML/JWT/GraphQL/PARAMS), mirroring the History detail decode strip. The selected
    # row is fixed while the detail is open, so this runs once per open (@decoded_index).
    private def decode_detail : Nil
      r = selected_result
      unless r
        clear_detail_decode
        return
      end
      return if @decoded_index == r.index # already decoded this row
      @decoded_index = r.index
      req = result_request_bytes(r)
      off, sep_w = req_head_end(req)
      req_head = off ? req[0, off] : req
      req_body = off ? req[(off + sep_w)..] : Bytes.empty
      tgt = request_target(req_head)
      @d_saml = Saml.from_flow(tgt, req_head, req_body, r.head, r.body)
      @d_jwts = Jwt.from_flow(tgt, req_head, req_body, r.head, r.body)
      @d_graphql = Graphql.from_flow(tgt, req_head, req_body)
      @d_form = FormData.from_flow(tgt, req_head, req_body)
    end

    private def clear_detail_decode : Nil
      @decoded_index = nil
      @d_saml = nil
      @d_jwts = [] of Jwt::Found
      @d_graphql = nil
      @d_form = nil
    end

    # Locate the head/body separator = the first blank line (LFLF or CRLFCRLF) in the
    # reconstructed request, mirroring Fuzz::ContentLength's left-to-right scan (the
    # template holds LF-joined text, so it's usually LFLF). Returns {offset, sep-width};
    # {nil, 0} when the request carries no body. Byte-level so a UTF-8 body can't skew it.
    private def req_head_end(bytes : Bytes) : {Int32?, Int32}
      i = 0
      while i + 1 < bytes.size
        return {i, 2} if bytes[i] == 0x0A_u8 && bytes[i + 1] == 0x0A_u8
        if i + 3 < bytes.size && bytes[i] == 0x0D_u8 && bytes[i + 1] == 0x0A_u8 &&
           bytes[i + 2] == 0x0D_u8 && bytes[i + 3] == 0x0A_u8
          return {i, 4}
        end
        i += 1
      end
      {nil, 0}
    end

    # The request-target (path?query) from the reconstructed request line — the decoders
    # read the GET-binding query from here (SAML Redirect, GraphQL GET), the same value
    # History passes as the flow's stored target.
    private def request_target(head : Bytes) : String
      line = String.new(head).each_line.first?.try(&.strip) || ""
      line.split(' ')[1]? || "/"
    end

    def selected_result : Fuzz::Result?
      rows = sorted_results # asked for an opened row too: it keeps the cursor on that row
      opened_row.try(&.result) || rows[@sel]?
    end

    # How often the sorted view may be rebuilt WHILE A RUN IS STREAMING. See `sorted_results`.
    SORT_REFRESH = 250.milliseconds

    # The memo keys on @results_rev, which bumps on EVERY appended result, so during a live
    # run it never hit and the rebuild below ran once per frame. Measured at 5,000 rows:
    # sort_by(:status) 615µs / 2.54MB per call, sort_by(:length) 378µs / 2.54MB,
    # matched-only select 49µs / 502kB — against a whole results-pane frame of ~239µs
    # (bench/fuzz_view_frame_bench.cr). At 20 fps that is ~50 MB/s of garbage, and the
    # allocation is the part that matters (AGENTS.md: allocation-shaped wins are real, CPU
    # micro-optimisations usually are not).
    #
    # Throttled rather than maintained incrementally so every results mutation still has one
    # source of truth. A sorted list of a streaming run re-ordering 20 times a second is
    # unreadable anyway; four times is plenty.
    #
    # The throttle applies only when the view COPIES. With the default `:index` and no
    # matched-only filter `rows` IS @results, so the cached array is the live one, new rows
    # appear with no rebuild at all, and there is nothing to go stale. A shape change (the
    # operator cycling the sort) misses the key outright and rebuilds on the next frame.
    private def reusable_sorted_cache : Array(Fuzz::Result)?
      c = @sorted_cache
      return nil unless c && @sorted_cache_sort == @sort && @sorted_cache_matched == @matched_only
      return nil unless @sorted_cache_group == group_key
      return c if @sorted_cache_rev == @results_rev
      return c if @running && copies_results? && Time.instant - @sorted_cache_at < SORT_REFRESH
      nil
    end

    private def sorted_results : Indexable(Fuzz::Result)
      # The default index view reads the live deque directly: no copy per streamed result.
      return @results unless copies_results?
      if cached = reusable_sorted_cache
        return cached
      end
      held = held_row
      rows = @matched_only ? @results.select(&.matched?) : @results.to_a
      sorted =
        if @grouped
          group_rows(rows)
        else
          # Length and time put the largest first: the outlier is what a sweep is sorted for,
          # and a list growing at its far end hid it behind `End` on every refresh.
          case @sort
          when :status then rows.sort_by { |r| r.status || -1 }
          when :length then rows.sort_by { |r| -r.length }
          when :words  then rows.sort_by(&.words)
          when :time   then rows.sort_by { |r| -r.duration_us }
          else              rows
          end
        end
      if held && (at = row_position(sorted, held))
        @sel = at
      end
      @sorted_cache = sorted
      @sorted_cache_rev = @results_rev
      @sorted_cache_sort = @sort
      @sorted_cache_matched = @matched_only
      @sorted_cache_group = group_key
      @sorted_cache_at = Time.instant
      sorted
    end

    # A cursor still on the first row has picked nothing: it stays at the top, where a
    # largest-first order puts the row worth reading. Held to its row, it sank with it and took
    # the viewport along. An open detail has picked its row.
    private def cursor_resting? : Bool
      @sel == 0 && @focus != :detail
    end

    # A copied view is rebuilt under the cursor while a run streams: a late hit lands above it
    # in index order (#1432), and every other order reshuffles as rows arrive. `@sel` is a
    # position, so the cursor, and an open detail with it, moved to whatever row took that
    # position. This is the row the cursor is on in the cache being replaced, when that cache
    # has this same shape, for the rebuild to find again: a grouped header by its cluster (its
    # representative row can change), any other row by its result index.
    private def held_row : {Int64?, Int64}?
      return nil if cursor_resting?
      return nil unless (cache = @sorted_cache) && (row = cache[@sel]?)
      return nil unless @sorted_cache_sort == @sort && @sorted_cache_matched == @matched_only && @sorted_cache_group == group_key
      line = @grouped ? @group_lines[@sel]? : nil
      {line.try { |l| l.header ? l.cluster.id : nil }, row.index}
    end

    # Where `held` is in the rebuilt list. Index order answers with the next row on once the
    # window has evicted it; any other order only with the row itself.
    private def row_position(sorted : Indexable(Fuzz::Result), held : {Int64?, Int64}) : Int32?
      cluster, index = held
      if @grouped
        return @group_lines.index { |l| l.header && l.cluster.id == cluster } if cluster
        return (0...sorted.size).find { |i| sorted[i].index == index && !@group_lines[i]?.try(&.header) }
      end
      return sorted.bsearch_index { |r| r.index >= index } if @sort == :index
      sorted.index { |r| r.index == index }
    end

    # Put the cursor back on `row` after the operator changed the view's shape under it (the
    # sort column, the matched-only lens), so the row being read stays the row selected.
    private def reselect(row : Fuzz::Result?) : Nil
      return unless row
      if at = row_position(sorted_results, {nil.as(Int64?), row.index})
        @sel = at
      end
    end

    # Does the current view shape COPY @results, or hand it back as-is? `:index` with no
    # matched-only filter is the identity, and an identity needs neither a rebuild nor a
    # throttle — this is what keeps the default view perfectly live.
    private def copies_results? : Bool
      @sort != :index || @matched_only || @grouped
    end

    # What the grouped projection depends on beyond the rows: its order and which clusters are
    # open. nil when ungrouped, so a cached flat list is never mistaken for a grouped one.
    private def group_key : {Fuzz::Clusters::Order, Int32}?
      @grouped ? {@group_order, @expanded_rev} : nil
    end

    # The grouped list: each cluster's header (its lowest-index member still in the window, or
    # the cluster's own metrics-only representative once the window has evicted them all), then
    # its window members in index order when it is expanded. `@group_lines` is rebuilt beside
    # it, so line `i` describes row `i`. `rows` is already matched-only-filtered when that lens
    # is on, and then only clusters holding a match are listed.
    private def group_rows(rows : Array(Fuzz::Result)) : Array(Fuzz::Result)
      members = Hash(Int64, Array(Fuzz::Result)).new
      rows.each { |r| (members[Fuzz::Clusters.key(r)[0]] ||= [] of Fuzz::Result) << r }
      lines = [] of GroupLine
      out = [] of Fuzz::Result
      outside = Set(Int64).new
      @clusters.sorted(@group_order, @matched_only).each do |c|
        mem = members[c.id]?.try(&.sort_by!(&.index)) || [] of Fuzz::Result
        if first = mem.first?
          out << first
        else
          rep = c.head(@matched_only)
          out << rep
          outside << rep.index
        end
        lines << GroupLine.new(c, true, mem.size)
        next unless @expanded.includes?(c.id)
        mem.each_with_index do |m, k|
          next if k == 0
          out << m
          lines << GroupLine.new(c, false, mem.size)
        end
      end
      @group_lines = lines
      @outside_reps = outside
      out
    end

    # --- template editing ----------------------------------------------------
    # Characters the last `template_insert` replaced — see TextArea#last_replaced.
    def template_last_replaced : Int32
      @editor.last_replaced
    end

    def template_insert(ch : Char) : Nil
      # Marker-in-marker guard: a §/¦ typed inside (or flush against) a closed marker is
      # auto-escaped to a §§/¦¦ literal so the structure survives (Template.insert_breaks_marker?).
      if Fuzz::Template.delimiter?(ch) && Fuzz::Template.insert_breaks_marker?(@editor.text, @editor.cursor_offset, ch, marker_spans)
        @editor.insert_pair(ch)
      else
        @editor.insert(ch)
      end
      @editor.set_preedit("")
      @dirty = true
    end

    # --- marker structure guards (delimiter delete / nesting) --------------------
    # When a backspace here would delete a §/¦ that structures a closed marker, the {a, b}
    # span of that marker (fed to the strip-confirm) — else nil.
    def marker_break_on_backspace : {Int32, Int32}?
      return nil if marker_spans.empty?
      Fuzz::Template.structural_marker_at(@editor.text, @editor.cursor_offset - 1, marker_spans)
    end

    # Same, for a forward-delete (the char UNDER the caret).
    def marker_break_on_delete : {Int32, Int32}?
      return nil if marker_spans.empty?
      Fuzz::Template.structural_marker_at(@editor.text, @editor.cursor_offset, marker_spans)
    end

    # 1-based ordinal of the closed marker at `span` — for the confirm copy ("marker §N").
    def marker_ordinal(span : {Int32, Int32}) : Int32
      (marker_spans.index(span) || 0) + 1
    end

    # Confirmed strip: drop the whole marker at `span`, keeping only its raw value; caret to
    # the freed value's end. One undoable edit, so prior edits stay undoable. Dirties the tab.
    def strip_marker_span(span : {Int32, Int32}) : Nil
      new_text, caret = Fuzz::Template.strip_marker(@editor.text, span)
      # `caret` is an offset into the LF projection, which is what `replace_all` →
      # `place_at_offset` walks (@lines is CR-free), so restoring the terminators is caret-safe.
      @editor.replace_all_keeping_eols(new_text, caret)
      @dirty = true
    end

    def template_newline : Nil
      @editor.insert_newline
      @dirty = true
    end

    # Splice a whole bracketed paste in as ONE edit instead of N keystrokes — the Repeater's
    # `edit_paste`, same refusal and same reason (a pasted `§`/`¦` needs the per-character
    # marker guard, so it goes back to the keystroke path; the Runner replays it).
    def template_paste(text : String) : Bool
      return false unless template_text_editing?
      return false if text.includes?(Fuzz::Template::MARKER) || text.includes?(Fuzz::Template::CHAIN_SEP)
      @editor.insert_text(text)
      @dirty = true
      true
    end

    def template_backspace : Nil
      before = @editor.edits
      @editor.backspace
      @dirty = true if @editor.edits != before # no-op at buffer start — don't dirty the tab
    end

    # ⌃Z in the TEMPLATE editor. The Repeater's request pane has had this since it grew an
    # editor and the Fuzzer's — the same `TextArea`, holding the same captured request — did
    # not, so an accidental keystroke over a seeded template was permanent. Gated on a real
    # edit for the reason `RepeaterView#edit_undo` spells out: an empty undo stack must not
    # mark a tab dirty (which here would re-persist a template nobody changed).
    #
    # `redo` puts back what the last undo took. False when there was nothing to step to. READ
    # paints from the read cursor, so it adopts the caret the step restored.
    def template_undo(redo : Bool = false) : Bool
      return false if chain_pane_active?
      return false unless redo ? @editor.redo : @editor.undo
      @dirty = true
      @template_read.sync_from(@editor) unless template_insert?
      true
    end

    # `selecting` is the Shift half of ⇧←/→/↑/↓ — it extends the INSERT-mode selection from
    # its anchor instead of collapsing it. `TextArea#move` implements both ends (the band, the
    # ⌫/Del that removes a selection, replace-on-type); this pane only had the plain motion,
    # so ⇧arrows moved the caret and quietly selected nothing while the READ pane's footer
    # advertised "⇧arrows select" one keypress away.
    def template_move(dr : Int32, dc : Int32, selecting : Bool = false) : Nil
      @editor.move(dr, dc, selecting: selecting)
    end

    # Whether the TEMPLATE editor holds a non-empty INSERT-mode selection (the READ pane's
    # selection is `@template_read`'s — see `pane_selection?`).
    def template_insert_selection? : Bool
      @editor.selection?
    end

    # Home/End: caret to line start/end — pure navigation, no dirty. `selecting` is the Shift
    # half (extends instead of collapsing), like the arrows.
    #
    # These move the EDITOR's caret directly, so READ mode has to adopt the result — the anchor
    # rules live in `@template_read`, and the per-frame `paint_chrome` (its `sync_from`)
    # copies cy/cx while leaving the anchor alone. Without `sync_to`: a plain Home left the anchor
    # where it was and painted a band from there to column 0, over a selection the operator had
    # just collapsed — and `y` then copied "" because the band's two ends had crossed. ⇧Home/⇧End
    # planted no anchor at all and extended nothing. `sync_to` is the helper written for exactly
    # this pair; Notes, Issues, Project and the Decoder input all already call it.
    def template_home(selecting : Bool = false) : Nil
      @editor.home(selecting)
      @template_read.sync_to(@editor, selecting: selecting) unless template_insert?
    end

    def template_end(selecting : Bool = false) : Nil
      @editor.end_of_line(selecting)
      @template_read.sync_to(@editor, selecting: selecting) unless template_insert?
    end

    # Home/End in READ, ⌃/⌥ included — see `RepeaterView#request_read_motion_key`: the READ
    # arm called `template_home`/`template_end` whatever the modifier, so ⌃End landed on the
    # line's end while INS (`buffer_jump?`) went to the buffer's.
    def template_read_motion_key(ev : Termisu::Event::Key) : Bool
      return false if template_insert?
      @template_read.handle_motion_key(@editor, ev)
    end

    # ⌃/⌥ + Home/End — the buffer's start/end rather than the line's.
    def template_buffer_start(selecting : Bool = false) : Nil
      @editor.to_buffer_start(selecting)
    end

    def template_buffer_end(selecting : Bool = false) : Nil
      @editor.to_buffer_end(selecting)
    end

    # PageUp / PageDown, sized from the editor's own last rendered height.
    def template_page(dir : Int32, selecting : Bool = false) : Nil
      @editor.page(dir * @editor.page_rows, selecting: selecting)
    end

    # ⌃/⌥ + ←/→ — one word instead of one character. Pure motion.
    def template_word_move(dir : Int32, selecting : Bool = false) : Nil
      dir < 0 ? @editor.word_left(selecting) : @editor.word_right(selecting)
    end

    # ⌥⌫ — delete back to the previous word boundary as one undo step.
    def template_delete_word : Nil
      before = @editor.edits
      @editor.delete_word_left
      @dirty = true if @editor.edits != before
    end

    # Forward-delete the char under the caret — a content edit, gated like its ⌫ twin above:
    # at end-of-buffer `TextArea#delete` returns early without bumping `#edits`, and dirtying
    # the tab there re-persists a template nobody changed. The Repeater's and the Intercept
    # pane's `edit_delete` already read `edits`; this one was the copy that did not.
    def template_delete : Nil
      before = @editor.edits
      @editor.delete
      @dirty = true if @editor.edits != before
    end

    def template_read_move(dr : Int32, dc : Int32, selecting : Bool = false) : Nil
      return if template_insert? || chain_pane_active?
      @template_read.move(@editor, dr, dc, selecting: selecting)
    end

    # READ-mode top / bottom of the template (`editor.top` / `editor.bottom`).
    def template_read_to_edge(dir : Int32) : Nil
      return if template_insert? || chain_pane_active?
      @template_read.to_edge(@editor, dir)
    end

    # PageUp / PageDown with the pane in READ mode — a screenful of the editor that draws it.
    def template_read_page(dir : Int32, selecting : Bool = false) : Nil
      template_read_move(dir * @editor.page_rows, 0, selecting: selecting)
    end

    # `chain_pane_active?` still bails — the ^Q chain sub-pane owns the wheel while it is up,
    # so scrolling the template underneath it would move a pane the operator is not in.
    # `template_insert?` does NOT, and that was the defect: the guard read the MODE, not the
    # pane, so the wheel died the moment `i` was pressed. Same reasoning as
    # `RepeaterController#handle_wheel`'s dropped `unless v.request_insert?` — INS is the same
    # pane showing the same bytes, and `scroll_view` pulls the caret into the new window so the
    # next keystroke lands where the operator is looking.
    def template_scroll_view(step : Int32) : Nil
      return if chain_pane_active?
      @editor.scroll_view(step)
    end

    # One selection model per mode — see RepeaterView#request_copy_text, which this mirrors.
    # Changes together with `pane_selection?`'s :template arm.
    def template_copy_text : String
      if pane_insert?(:template)
        @editor.selection_text || @template_read.copy_text(@editor)
      else
        @template_read.copy_text(@editor)
      end
    end

    def template_copy_all_text : String
      @template_read.copy_all(@editor)
    end

    def pane_copy_text : String
      case @focus
      when :template then template_copy_text
      when :target   then target_copy_text
      when :detail   then detail_copy_text
      else                ""
      end
    end

    def pane_copy_all_text : String
      case @focus
      when :template then template_copy_all_text
      when :target   then @target
      when :detail   then detail_copy_all_text
      when :results  then result_copy_text
      else                ""
      end
    end

    # The selected RESULTS row as one line, for `y`: its number, payload, status, and size or
    # the error, the way the Miner's finding copies. Full text, where the row on screen is cut.
    def result_copy_text : String
      return "" unless r = selected_result
      parts = ["##{r.index}", r.payloads.join(", ")]
      @run_group_size.try { |size| parts << "group #{Fuzz.group_of(r.index, size)}" }
      parts << (r.status.try(&.to_s) || (r.error ? "ERR" : "no response"))
      if err = r.error
        parts << err
      else
        parts << "#{r.length}b" << Gori.plural(r.words, "word") << Fmt.dur(r.duration_us)
      end
      parts.reject!(&.empty?)
      parts.join(" · ")
    end

    def pane_selection? : Bool
      case @focus
      # INS has its own selection model (the editor's `@sel_anchor`); reporting only the READ
      # side made a visible ⇧arrow band uncopyable — see RepeaterView#pane_selection?.
      when :template then pane_insert?(:template) ? @editor.selection? : @template_read.selection?(@editor)
      when :target   then !pane_insert?(:target) && @target_read.selection?(@target_field == :sni ? @scx : @tcx)
      when :detail   then detail_navigable? && @detail_read.selection?
      else                false
      end
    end

    def pane_select_line : Nil
      case @focus
      when :template
        return if pane_insert?(:template)
        @template_read.select_line(@editor)
      when :target
        return if pane_insert?(:target)
        @tcx = @target_read.select_line(@target.size)
      when :detail
        return unless detail_navigable?
        sync_detail_source
        @detail_read.select_line
      end
    end

    def pane_clear_selection : Nil
      case @focus
      when :template then @template_read.clear_selection
      when :target   then @target_read.clear_selection
      when :detail   then @detail_read.clear_selection
      end
    end

    # --- config serialization ------------------------------------------------
    private def session_config : Fuzz::SessionConfig
      Fuzz::SessionConfig.new(@config, @matcher, @http2, @sni, @sets, @extractor_columns,
        @s_stop_on, @s_grpc_fields, @s_macro_steps, @s_macro_every, @s_macro_expect, @s_macro_on_failure).tap do |state|
        state.evidence = @evidence_override
        state.http3 = @http3
        state.options = @session_options
        # Preserve malformed options so a save never turns an inert row into an armed default.
        state.apply_options_raw(@session_options_raw) if @session_options_error
        state.unread = @session_unread.merge(unread_buffers)
      end
    end

    # What the Advanced card holds that does not read, as typed, by its key in the saved row.
    private def unread_buffers : Hash(String, JSON::Any)
      bad = {} of String => JSON::Any
      number_buffers.each { |(key, _, buf)| bad[key] = JSON::Any.new(buf) unless number_reads?(key, buf) }
      bad["match_regex"] = JSON::Any.new(@s_m_regex) if !@s_m_regex.empty? && @matcher.match_regex.nil?
      bad["filter_regex"] = JSON::Any.new(@s_f_regex) if !@s_f_regex.empty? && @matcher.filter_regex.nil?
      bad
    end

    # A stored pattern that does not compile is shown as stored, so the Advanced overlay edits
    # what the row holds: left as is it stays refused (`regex_error` and the unread entry both
    # say so), and clearing or correcting it is the "set it again" the refusal asks for.
    #
    # A number's text moves to its row whole: the row refuses the run until it reads.
    private def show_unread_buffers : Nil
      @session_unread["match_regex"]?.try(&.as_s?).try { |src| @s_m_regex = src }
      @session_unread["filter_regex"]?.try(&.as_s?).try { |src| @s_f_regex = src }
      @s_conc = taken_unread("concurrency") || @s_conc
      @s_rate = taken_unread("rps") || @s_rate
      @s_timeout = taken_unread("timeout_s") || @s_timeout
      @s_retries = taken_unread("retries") || @s_retries
      @s_max_req = taken_unread("max_requests") || @s_max_req
      @s_stop_after = taken_unread("stop_after_matches") || @s_stop_after
    end

    private def taken_unread(key : String) : String?
      @session_unread.delete(key).try(&.as_s?)
    end

    def config_json : String
      commit_buffers # fold edited buffers into @config/@matcher before serializing
      session_config.to_json
    end

    private def apply_config_json(raw : String) : Nil
      state = session_config
      applied = state.apply_json(raw)
      Fuzz::SessionOptions.new.apply_config(@config) if @session_options
      @session_options = state.options
      @session_options_error = state.options_error
      @session_options_raw = state.options_raw_json
      @session_unread = state.unread
      @evidence_override = state.evidence
      @evidence = state.evidence == true unless state.evidence.nil?
      @editor.env_literal_source = @evidence ? @evidence_env_seed : nil
      @http2 = state.http2? && !state.http3?
      @http3 = state.http3?
      @sni = state.sni
      @sets = state.sets
      @extractor_columns = state.extractor_columns
      @s_stop_on = state.stop_on
      @s_grpc_fields = state.grpc_fields
      @s_macro_steps = state.macro_steps
      @s_macro_every = state.macro_every
      @s_macro_expect = state.macro_expect
      @s_macro_on_failure = state.macro_on_failure
      sync_buffers if applied
      show_unread_buffers
    end

    # --- rendering -----------------------------------------------------------
    def render(screen : Screen, rect : Rect, focused : Bool = true, *, menu : Shortcut::Menu? = nil) : Nil
      return if rect.empty?
      unless @loaded
        TrafficEmptyState.render(screen, rect, variant: :fuzzer, title: "no request loaded")
        return
      end
      target, top, bottom = stack_rects(rect)
      render_target(screen, target, focused && @focus == :target)
      return if top.h <= 0
      render_top(screen, top, focused)
      render_bottom(screen, bottom, focused, menu) if bottom.h > 0
      render_chain_overlay(screen, rect) if @chain_focused # centered ^Q modal ON TOP (replaces the old split)
    end

    # The body's three horizontal bands — TARGET, the template/config row, and the
    # results-or-detail row — in one place because `render`, `pane_at` and the detail
    # hit-tests all need them and each used to re-derive `target_h` / `top_h` by hand. A
    # `top.h` of 0 means the body is too short for anything under TARGET (render bails, the
    # hit-tests answer nil), which is the `rest.h <= 0` guard those copies carried.
    private def stack_rects(rect : Rect) : {Rect, Rect, Rect}
      target_h = {rect.h, target_card_h}.min
      target = Rect.new(rect.x, rect.y, rect.w, target_h)
      rest_h = {rect.h - target_h, 0}.max
      empty = Rect.new(rect.x, rect.y + target_h, rect.w, 0)
      return {target, empty, empty} if rest_h <= 0
      rest_y = rect.y + target_h
      top_h = {rest_h * 45 // 100, 5}.max
      top_h = rest_h if rest_h < 6
      {target,
       Rect.new(rect.x, rest_y, rect.w, top_h),
       Rect.new(rect.x, rest_y + top_h, rect.w, {rest_h - top_h, 0}.max)}
    end

    private def render_top(screen : Screen, rect : Rect, focused : Bool) : Nil
      half = {(rect.w - 1) // 2, 1}.max
      left = Rect.new(rect.x, rect.y, half, rect.h)
      right = Rect.new(rect.x + half + 1, rect.y, {rect.w - half - 1, 0}.max, rect.h)
      tmpl_focused = focused && @focus == :template
      render_template(screen, left, tmpl_focused && !@chain_focused) # dimmed while the ^Q modal owns focus
      render_config(screen, right, focused && @focus == :config)
    end

    # The ^Q chain editor modal over the whole tab, bound to the marker the cursor sat in
    # when ^Q was pressed. Shows the value, the editable chain, and a live transform
    # preview. Keys route here via the controller (chain_pane_active?).
    private def render_chain_overlay(screen : Screen, area : Rect) : Nil
      value = Fuzz::Template.value_at(@editor.text, @chain_marker_cursor) || ""
      ChainOverlay.render(screen, area, "CHAIN · #{marker_label}", value, @chain_pane)
    end

    private def render_bottom(screen : Screen, rect : Rect, focused : Bool, menu : Shortcut::Menu?) : Nil
      if @focus == :detail
        render_detail(screen, rect, focused) # full width — detail is unchanged
        return
      end
      vw = @show_dist ? dist_width(rect.w) : 0
      if vw <= 0
        render_results(screen, rect, focused, menu) # graceful: full width
      else
        rw = rect.w - vw - 1 # results width minus the 1-col gap (mirrors render_top)
        render_results(screen, Rect.new(rect.x, rect.y, rw, rect.h), focused, menu)
        render_dist(screen, Rect.new(rect.x + rw + 1, rect.y, vw, rect.h)) # read-only sidebar
      end
    end

    # Sidebar width for a bottom rect `w` cols wide, or 0 (no sidebar) when too narrow.
    private def dist_width(w : Int32) : Int32
      return 0 if w < DIST_MIN_TOTAL
      vw = {w * 30 // 100, DIST_MAX_VW}.min
      vw < DIST_MIN_VW ? 0 : vw
    end

    def toggle_dist : String
      @show_dist = !@show_dist
      @show_dist ? "distribution shown" : "distribution hidden"
    end

    SNI_BADGE = " SNI "

    private def render_target(screen : Screen, rect : Rect, focused : Bool) : Nil
      return if rect.h < 2
      ins = focused && target_insert?
      Frame.card(screen, rect, "TARGET", bg: Theme.bg, border: Frame.pane_border(focused))
      # The REAL mode, not `ins` — `target_chrome_hit` measures the bare `target_insert?`, and the
      # two labels are different widths. See `Frame.mode_badge`.
      Frame.mode_badge(screen, rect.right - 1, rect.y, rect.x + 8, target_insert?)
      # An at-a-glance SNI marker on the top border, CHAINED left of the mode chip rather
      # than placed at `rect.right - size - 1` — which is inside the mode chip's own cells.
      # Setting an override used to paint over the right of ` READ `, leaving `↵: SNI ` on
      # the border, and `target_chrome_hit` still measured the full mode rect underneath, so
      # clicking the visible SNI letters toggled insert. Repeater hit this first and fixed it
      # the same way (`repeater_view.cr#target_chrome_chain`); this is that fix, ported.
      if sni_x = target_sni_x(rect)
        screen.text(sni_x, rect.y, SNI_BADGE, Theme.text_bright, Theme.accent_bg)
      end
      draw_target_row(screen, rect, rect.y + 1, TARGET_PREFIX, @target, @tcx,
        focused && @target_field == :url, ins)
      if sni_active? && rect.h >= 4
        draw_target_row(screen, rect, rect.y + 2, SNI_PREFIX, @sni, @scx,
          focused && @target_field == :sni, ins)
      end
    end

    # The TEMPLATE card's title, naming a field-framed transport. Drawn by `render_template` and
    # measured by `template_chrome_hit`, which must agree on its width.
    def template_label : String
      @http3 ? "TEMPLATE (h3)" : (@http2 ? "TEMPLATE (h2)" : "TEMPLATE")
    end

    private def render_template(screen : Screen, rect : Rect, focused : Bool) : Nil
      return if rect.w < 2 || rect.h < 2
      spans = marker_spans
      pc = spans.size
      label = template_label
      ins = focused && (template_insert? || @chain_focused)
      Frame.card(screen, rect, label, bg: Theme.bg, border: Frame.pane_border(focused))
      badge = " §#{pc} "
      min_x = rect.x + label.size + 4
      # RUN rides the TEMPLATE border as the primary action — rightmost, mirroring the
      # Repeater's SEND so the muscle memory transfers. A gold button while idle, recessed
      # while a run streams (^X stops it). The old CONFIG "Run" row is gone; the request-count
      # estimate stays there as a passive summary (render_run_summary).
      run_x = Frame.action_badge(screen, rect.right - 1, rect.y, min_x, "RUN", !running?)
      # No PRETTY chip beside it: prettifying the template is an action with no state to show,
      # so the chip was a key hint dressed as a toggle. `^U` is in the pane's footer.
      pretty_x = run_x
      # The mode chip states the pane's REAL mode, not `focused && …`: `template_chrome_hit` and
      # `apply_chrome_click` both read `template_insert?` alone, so gating the LABEL on focus made
      # an unfocused pane that had retained INS draw " READ " (8 cols) over a 5-col " INS " hit
      # rect — dead cells on the left of the chip — and a click on a chip reading "READ" then
      # EXITED insert mode. Focus is still carried, by the border colour below.
      mode_x = Frame.mode_badge(screen, pretty_x, rect.y, min_x, template_insert? || @chain_focused)
      # …and `§N` chains off the mode chip's left edge. It used to be drawn at `pretty_x - 4`,
      # which is INSIDE the mode badge — so it overwrote the label's tail and the border read
      # "↵: §2", destroying the mode chip and leaving the marker count ambiguous. Every other
      # badge on every other pane chains off its neighbour's returned left x; this one did not.
      badge_x = mode_x - badge.size
      screen.text(badge_x, rect.y, badge,
        pc > 0 ? Theme.text_bright : Theme.muted, pc > 0 ? Theme.accent_bg : Theme.bg) if badge_x >= min_x
      # Marker i ↔ position i ↔ generator.set_for(i). The value gets the position hue; a
      # trailing ¦chain (Decoder transform-on-send) is over-painted with a neutral band so
      # it reads as metadata, not payload. Colours resolved fresh each frame (offsets are
      # colour-free); marker_regions is 1:1 with `spans`, so the config chips stay in sync.
      bg = [] of {Int32, Int32, Color}
      conceal = [] of {Int32, Int32}
      marker_regions.each_with_index do |region, i|
        a, sep, close = region
        bg << {a, close + 1, Theme.marker_bg(i)} # band spans the whole marker; the conceal-aware paint skips hidden cells
        conceal << {sep, close} if sep < close   # hide the ¦chain inline (kept in the buffer → tooltip + ^Q overlay)
      end
      @editor.bg_regions = bg
      @editor.conceal_spans = conceal
      # A marker WITHOUT a chain says so too ("no chain yet · ^Q edit · ^O sets"). That is the
      # state a freshly auto-marked template is in for every one of its positions, i.e. the one
      # an operator meets first and the one that used to say nothing. It rides the bottom
      # border (`draw_chain_hint`), not the caret tooltip: that is a row over the template's
      # next line, and it hid the Host value being edited under line 1. Only a REAL chain keeps
      # the tooltip — it shows bytes the buffer conceals. nil (outside every marker) draws nothing.
      commands = update_chain_peek(focused, ins)
      inner = rect.inset(1, 1)
      read_active = focused && !ins
      @editor.render(screen, inner, cursor: ins, highlight: :request, peek: focused, gauge: true, gauge_focused: focused)
      draw_chain_hint(screen, rect, commands)
      # READ-mode over-paint (selection band + block caret) on top of the frame the editor drew.
      #
      # Band and caret both go through the EDITOR, which owns the concealed-run map. This pane is
      # THE place operators write `§value¦chain§`, and the `¦chain` is concealed here — so measuring
      # a span on the raw line put the tint and the caret N columns right of the text they addressed
      # (N = the hidden width to their left), and re-drawing the raw segment for the band put the
      # hidden chain back on screen: selecting a line UNCONCEALED it and shifted the rest of the row.
      # The copy was right all along (it reads buffer coordinates), so the band highlighted different
      # bytes than `y` copied. See the READ-mode over-paint seam in `text_area.cr`.
      #
      # `TextReadState#paint_chrome` inverts the row list the editor actually drew instead of an
      # `li - scroll` sum, which stopped being the screen row the moment this pane soft-wrapped.
      @template_read.paint_chrome(screen, inner, @editor, read_active)
    end

    # The calm CONFIG summary: a header, the payload-set rows + an Add row, then the
    # Mode / Advanced rows + a passive run-size read-out anchored at the bottom. One row
    # cursor (@cfg_row), no text field, no caret — so ←/→ can only cycle a value. All editing
    # drills into the Set / Advanced overlays; the run itself is the TEMPLATE's RUN badge.
    private def render_config(screen : Screen, rect : Rect, focused : Bool) : Nil
      return if rect.w < 2 || rect.h < 2
      Frame.card(screen, rect, "CONFIG", bg: Theme.bg, border: Frame.pane_border(focused))
      Frame.border_meta(screen, rect, "CONFIG", "next run", fg: Theme.yellow) if edited_since_run_start?
      inner = rect.inset(1, 1)
      return if inner.h < 1
      mx = inner.right

      # Text sits one column in from the border (headers at +1, rows at +2), like the
      # TEMPLATE card's gutter beside it; selection bands still span the whole interior.
      screen.text(inner.x + 1, inner.y, "PAYLOAD SETS", Theme.muted, Theme.bg)
      mcount = marker_spans.size
      if hint = sets_hint(mcount)
        hx = inner.x + 14
        screen.text(hx, inner.y, hint, Theme.muted, Theme.bg, width: {mx - hx, 1}.max)
      end

      # Mode / Together / Advanced + the run-size read-out anchor to the bottom 4 rows; the sets
      # list + Add row fill the space between the header and that tail (windowed if they overflow).
      #
      # The tail SHRINKS rather than climbing into the sets. `{inner.bottom - 3, inner.y + 1}.max`
      # used to clamp `tail_top` onto the sets' own first row, and since neither writer pads its
      # row, Mode landed ON a set row with the set text bleeding through its gaps
      # ("Modeist‹ sniper ›hP×N,four,…"); with no sets the Add row landed on the "PAYLOAD SETS"
      # header and — it DOES pad — erased it. Reserve the header plus one sets row first, then
      # hand the tail what is left, dropping Together (the read-out names it when it is on), then
      # the read-out, then Advanced, then Mode.
      tail_rows = (inner.h - 2).clamp(0, 4)
      tail_top = inner.bottom - tail_rows
      # Too short for that layout to keep every cursor row (the sets need their Add row, or a
      # windowed set + its overflow hint + Add): while the card holds the cursor, scroll one
      # list of cursor rows instead, so the row the footer describes is always a row on screen.
      # Unfocused it keeps the anchored layout: the set and Mode are the summary worth reading.
      if focused && inner.h - 5 < { {@sets.size, 1}.max + 1, 3 }.min
        return render_config_rows(screen, inner, inner.y + 1, focused)
      end
      render_sets(screen, inner, inner.y + 1, focused, tail_top)
      render_config_tail(screen, inner, tail_top, tail_rows, focused)
    end

    # `rows` is how many the sets left, 0 to 4.
    private def render_config_tail(screen, inner : Rect, y : Int32, rows : Int32, focused : Bool) : Nil
      render_mode_row(screen, inner, y, focused) if rows >= 1
      render_together_row(screen, inner, y + 1, focused) if rows >= 4
      below = y + (rows >= 4 ? 2 : 1)
      render_advanced_row(screen, inner, below, focused) if rows >= 2
      render_run_summary(screen, inner, below + 1) if rows >= 3
    end

    # The short card: every cursor row (sets, Add, Mode, Together, Advanced) in one window over
    # [y0, inner.bottom) that follows `@cfg_row`. The run read-out is passive and gives way.
    private def render_config_rows(screen, inner : Rect, y0 : Int32, focused : Bool) : Nil
      n = inner.bottom - y0
      return if n < 1
      pp = @config.mode.per_position?
      @cfg_scroll = Viewport.scroll_to_show(@cfg_row, @cfg_scroll, n, config_row_count)
      stop = {@cfg_scroll + n, config_row_count}.min
      (@cfg_scroll...stop).each_with_index do |row, k|
        y = y0 + k
        if row < @sets.size
          render_set_row(screen, inner, y, @sets[row], row, set_selected?(row), focused, pp)
        else
          case CONFIG_TAIL[row - @sets.size]
          when :add      then draw_add_row(screen, inner, y, focused, inner.bottom)
          when :mode     then render_mode_row(screen, inner, y, focused)
          when :together then render_together_row(screen, inner, y, focused)
          else                render_advanced_row(screen, inner, y, focused)
          end
        end
      end
    end

    # Payload-set rows within [y0, limit), followed by the "+ Add payload set…" row.
    # `limit` is the first row the bottom tail occupies, so sets never overwrite it.
    private def render_sets(screen, inner : Rect, y0 : Int32, focused : Bool, limit : Int32) : Nil
      return if y0 >= limit           # the tail owns every row under the header — nothing to fill
      pp = @config.mode.per_position? # set i → marker i (Pitchfork/ClusterBomb)
      # REAL rows. This used to be `{limit - y0, 1}.max`, which fabricated a row the pane did
      # not have and put the first set (or the Add row) on top of the tail.
      avail = limit - y0
      if @sets.empty?
        screen.text(inner.x + 2, y0, "(no sets yet)", Theme.muted, Theme.bg)
        draw_add_row(screen, inner, y0 + 1, focused, limit)
        return
      end
      set_rows = {avail - 1, 1}.max # reserve the last available row for the Add row
      if @sets.size <= set_rows
        @cfg_scroll = 0
        y = y0
        @sets.each_with_index do |s, i|
          render_set_row(screen, inner, y, s, i, set_selected?(i), focused, pp)
          y += 1
        end
        draw_add_row(screen, inner, y, focused, limit)
      else
        visible = {set_rows - 1, 1}.max # 1 row for the overflow hint, 1 for Add
        # Only re-anchor scroll to the cursor when it's actually on a set row; on a tail
        # row (Add/Mode/Advanced/Run) current_set_index is nil, and defaulting it to 0
        # would snap a scrolled list back to the top on every render.
        @cfg_scroll =
          if idx = current_set_index
            Viewport.scroll_to_show(idx, @cfg_scroll, visible, @sets.size)
          else
            Viewport.clamp_scroll(@cfg_scroll, visible, @sets.size) # tail row: clamp only, never re-anchor
          end
        stop = {@cfg_scroll + visible, @sets.size}.min
        y = y0
        (@cfg_scroll...stop).each do |i|
          render_set_row(screen, inner, y, @sets[i], i, set_selected?(i), focused, pp)
          y += 1
        end
        above, below = @cfg_scroll, @sets.size - stop
        hint = above > 0 && below > 0 ? "… #{above} above · #{below} below" : (above > 0 ? "… #{above} above" : "… +#{below} more")
        screen.text(inner.x + 2, y, hint, Theme.muted, Theme.bg) if y < limit
        draw_add_row(screen, inner, y + 1, focused, limit)
      end
    end

    # Focus is NOT part of "is this row selected" — it decides how loudly the selection is
    # drawn, which is `render_set_row`'s business. Folded in here it erased the CONFIG cursor
    # outright whenever focus moved to a sibling pane, so coming back meant finding the row
    # again by eye.
    private def set_selected?(i : Int32) : Bool
      config_row == :set && current_set_index == i
    end

    # `limit` is the tail's first row: the Add row PADS its width, so an unbounded one
    # erased whatever the tail (or the header) had already drawn there.
    private def draw_add_row(screen, inner : Rect, y : Int32, focused : Bool, limit : Int32) : Nil
      return if y >= limit || y >= inner.bottom
      foc = focused && config_row == :add
      bg = foc ? Theme.accent_bg : Theme.bg
      screen.fill(Rect.new(inner.x, y, inner.w, 1), bg) if foc
      screen.text(inner.x + 2, y, "+ Add payload set…", foc ? Theme.text_bright : Theme.accent, bg, width: {inner.w - 2, 1}.max)
    end

    private def render_mode_row(screen, inner : Rect, y : Int32, focused : Bool) : Nil
      return if y >= inner.bottom
      foc = focused && config_row == :mode
      bg = foc ? Theme.accent_bg : Theme.bg
      screen.fill(Rect.new(inner.x, y, inner.w, 1), bg) if foc
      screen.text(inner.x + 1, y, "Mode", Theme.muted, bg)
      x = screen.text(inner.x + 10, y, "‹ #{@config.mode.label} ›", foc ? Theme.text_bright : Theme.text, bg)
      screen.text(x + 1, y, mode_formula, Theme.muted, bg) if x + 1 + mode_formula.size <= inner.right
    end

    # Lines its value up with the rows above and below it.
    private def render_together_row(screen, inner : Rect, y : Int32, focused : Bool) : Nil
      return if y >= inner.bottom
      foc = focused && config_row == :together
      bg = foc ? Theme.accent_bg : Theme.bg
      screen.fill(Rect.new(inner.x, y, inner.w, 1), bg) if foc
      screen.text(inner.x + 1, y, "Together", Theme.muted, bg)
      value = @config.race_count.try { |n| "#{n} at once" } || "off"
      screen.text(inner.x + 10, y, "‹ #{value} ›", foc ? Theme.text_bright : Theme.text, bg, width: {inner.w - 10, 0}.max)
    end

    private def render_advanced_row(screen, inner : Rect, y : Int32, focused : Bool) : Nil
      return if y >= inner.bottom
      foc = focused && config_row == :advanced
      bg = foc ? Theme.accent_bg : Theme.bg
      screen.fill(Rect.new(inner.x, y, inner.w, 1), bg) if foc
      screen.text(inner.x + 1, y, "Advanced", foc ? Theme.text_bright : Theme.muted, bg)
      dx = inner.x + 10
      summary = (advanced_set + [@session_options.try(&.summary)].compact).join(" · ").presence || "Engine · Match · Filter"
      screen.text(dx, y, "#{summary}  ⏎", Theme.muted, bg, width: {inner.right - dx, 1}.max) if dx < inner.right
    end

    # The match/filter rules and pacing this tab will run with, for the CONFIG row. It read
    # "Engine · Match · Filter" whatever was set, so a rule left over from the last sweep was
    # found only by opening the card; and a tab prepared by `gori run fuzz create` or MCP can
    # carry header, line, gRPC and delay settings the card has no row for.
    def advanced_set : Array(String)
      m = @matcher
      parts = [] of String
      { {"status", m.match_status, m.filter_status}, {"size", m.match_size, m.filter_size},
       {"words", m.match_words, m.filter_words}, {"lines", m.match_lines, m.filter_lines},
       {"time", m.match_time, m.filter_time}, {"grpc", m.match_grpc, m.filter_grpc},
       {"header", m.match_header, m.filter_header},
       {"regex", m.match_regex.try(&.source), m.filter_regex.try(&.source)},
      }.each do |name, match, filter|
        parts << "match #{name} #{match}" if match.presence
        parts << "filter #{name} #{filter}" if filter.presence
      end
      @config.rps.try { |rps| parts << "#{rps.to_s.rchop(".0")} rps" }
      @config.throttle_ms.try { |ms| parts << "delay #{ms}ms" }
      parts
    end

    # A passive read-out of the run size (mode × sets × markers) at the CONFIG foot. NOT a
    # cursor row — the run action lives on the TEMPLATE border's RUN badge now; this just
    # reports what that badge will send, updating live as the config changes. Muted so it
    # reads as a summary, not a button. Blank when there are no sets yet (the empty-sets
    # guidance already fills that space); "unknown" when a set's size can't be sized cheaply.
    private def render_run_summary(screen, inner : Rect, y : Int32) : Nil
      return if y >= inner.bottom
      text =
        if size = @config.race_count
          together_summary(size)
        elsif n = run_request_count
          "↳ #{Fmt.count(n)} request#{n == 1 ? "" : "s"}"
        elsif @sets.empty?
          ""
        else
          "↳ run size unknown"
        end
      if cap = @config.max_requests
        # The wire cap: retries and redirect hops charge it, so it is not the same number as
        # the estimate above.
        text += "#{text.empty? ? "↳" : " ·"} cap #{Fmt.count(cap)}"
      end
      text = run_summary_framing(text)
      return if text.empty?
      screen.text(inner.x + 1, y, text, run_summary_tint, Theme.bg, width: {inner.w - 1, 1}.max)
    end

    # What a Together run sends: the sweep in groups, or copies of the request when there is
    # nothing to place, which says why the sets are not drawn from.
    private def together_summary(size : Int32) : String
      how = field_framed? ? "one packet" : "last-byte sync"
      unless grouped_run?
        return "↳ #{size} copies at once · #{how}#{@sets.empty? ? "" : " · no § mark, sets unused"}"
      end
      return "↳ groups of #{size} · #{how}" unless n = run_request_count
      groups = -(-n // size)
      "↳ #{Gori.plural(n, "request")} · #{groups > 1 ? "#{Fmt.count(groups)} groups of #{size}" : "all at once"} · #{how}"
    end

    # `text` plus whatever this run's FRAMING is about to do to the body — appended here rather
    # than inline above so the summary row keeps one job per method.
    #
    # Two facts, mutually exclusive by construction (a rewrite needs a declared Content-Length,
    # an unframed body needs none), so the row never carries both. The unframed one belongs on
    # this row and not only on the run-start status line, because that line is transient — the
    # next fuzz event overwrites it — while this is the durable read-out, and it is the fact
    # that costs the whole run rather than one header.
    private def run_summary_framing(text : String) : String
      text += "#{text.empty? ? "↳" : " ·"} body UNFRAMED" if unframed_body?
      text += "#{text.empty? ? "↳" : " ·"} CL recomputed" if rewrites_content_length?
      # A compressed gRPC seed: every changed message goes out re-compressed (#1629), so its
      # octets are gori's deflate stream rather than the capture's.
      if enc = @pending_grpc_fields.try(&.encoding)
        text += "#{text.empty? ? "↳" : " ·"} gRPC re-compressed #{enc}"
      end
      text
    end

    # …and its colour, ordered by cost: an unframed body means the origin read nothing at all.
    private def run_summary_tint : Color
      return Theme.red if unframed_body?
      rewrites_content_length? ? Theme.yellow : Theme.muted
    end

    # One Sets row. In per-position modes (pp) it carries a marker-coloured swatch + →N
    # chip tying it to template marker i (same tint marker i shows in the editor); the
    # chip draws AFTER the selection fill so it survives on the selected (accent_bg) row.
    private def render_set_row(screen, inner : Rect, y : Int32, s : SetSpec, i : Int32, sel : Bool,
                               focused : Bool, pp : Bool) : Nil
      bg = sel ? (focused ? Theme.accent_bg : Theme.selection_dim) : Theme.bg
      screen.fill(Rect.new(inner.x, y, inner.w, 1), bg) if sel
      fg = sel ? Theme.text_bright : Theme.text
      label = "#{i + 1} #{s.kind} #{s.display(inner.w)}"
      unless pp
        screen.text(inner.x + 2, y, label, fg, bg, width: {inner.w - 3, 1}.max)
        return
      end
      chip = "→#{i + 1}"
      cwid = 2 + chip.size + 1 # '▎' + ' ' + token + ' '
      cx = {inner.right - cwid, inner.x + 1}.max
      screen.text(inner.x + 2, y, label, fg, bg, width: {cx - inner.x - 3, 1}.max)
      screen.cell(cx, y, '▎', Theme.marker_hue(i), bg)
      screen.text(cx + 1, y, " #{chip} ", Theme.marker_fg, Theme.marker_bg(i))
    end

    # set_for(p) = @sets[p]? || @sets[0]: with fewer sets than markers the extras wrap
    # back to set 1; with more, the surplus sets are unused. 1-based to match the rows.
    # The header's note on sets the mode will not line up with markers, or nil. Sniper and
    # Battering ram draw from set 1 alone, so a second set is said here for as long as it is
    # true — the run-start line that also says it is overwritten by progress within a second.
    private def sets_hint(markers : Int32) : String?
      sets = @sets.size
      unless @config.mode.per_position?
        return sets > 1 ? "· set 2+ unused" : nil
      end
      return nil if sets == 0 || sets == markers
      sets < markers ? "· #{markers} markers, #{sets} sets — marker #{sets + 1}+ reuse set 1" : "· #{markers} markers — set #{markers + 1}+ unused"
    end

    private def mode_formula : String
      case @config.mode
      when .sniper?        then "P×N"
      when .battering_ram? then "N"
      when .pitchfork?     then "min(Nᵢ)"
      else                      "∏Nᵢ"
      end
    end

    # The RESULTS border's live count. ONE definition because `results_chrome_hit` has to
    # measure exactly the string `render_results` drew, or the badge hit-boxes shift.
    #
    # `requests` — the TRUE number of requests this run put on the target — is shown only
    # when it exceeds the payload count, which is precisely when retries or redirect hops
    # made them diverge. It used to be absent entirely: the header read the number of
    # RESULT ROWS, so a 3-payload sweep with `Follow redirects` on against a redirect chain
    # said `3 sent` for 18 requests at the origin, and `Retries 2` against a dead host said
    # `2 sent` for 3. For a tester inside an agreed request budget, or against anything that
    # rate-limits or alerts on volume, that is the number that matters, and the engine has
    # always published it (`Fuzz::Progress#requests`).
    # Public so a spec can assert on the exact string the border draws — the whole defect
    # was a header reporting a different number from the one on the wire.
    #
    # `width` is the RESULTS card's: given it, the label sheds its own ending-state additions
    # (the ending chip, then the `/total`) before it would push the DIST / MATCH badges off the
    # border. A lit MATCH is the only sign that the matched-only lens hides rows, so it outranks
    # them. `results_chrome_hit` passes the same width, so the hit boxes measure what was drawn.
    def results_count_label(width : Int32? = nil) : String
      p = @progress
      req = p ? p.requests : 0_i64
      if @running
        extra = req > (p ? p.sent : 0_i64) ? " · #{req} req" : ""
        running_label(p, extra, Time.instant - @run_clock_from, width)
      else
        extra = req > result_count ? " · #{req} requests" : ""
        window = results_windowed? ? " · showing #{retained_result_count}" : ""
        # The one STANDING statement that this run cannot be saved. `archive_failed?` was
        # written with no reader at all: the spool's failure was announced once, on the
        # run-start status line, and the completion toast then overwrote it — so a sweep whose
        # archive died read exactly like one that can still be promoted, and the only remaining
        # difference was a ⇧E that quietly does nothing. Beside `saved ##{id}` because the two
        # answer the same question and are mutually exclusive (a failed archive is never Saved).
        archive = archive_failed? ? " · archive unavailable" : ""
        saved = @saved_run_id.try { |id| " · saved ##{id}" } || ""
        # The row the run ended on (issue #1270), standing — the row itself can be scrolled
        # away, windowed out, or hidden by the matched-only lens.
        stop = FuzzerView.stop_chip(@run_stop_idx)
        fit_count_label(width, "#{extra} · #{hit_label}#{error_chip}", "#{stop}#{window}#{archive}#{saved}#{shapes_chip}")
      end
    end

    # The count while a run is out. Short of room for the badges, the clock is cut to the time
    # left, and `no match rule`, which the finished label says again, makes way for it. The
    # clock never makes the label longer than it is without one, unless there is room.
    def running_label(p : Fuzz::Progress?, extra : String, elapsed : Time::Span, width : Int32? = nil) : String
      sent = "running #{p ? p.sent : 0}/#{@run_total || "?"}#{extra}"
      rest = "#{error_chip}#{group_chip(p)}"
      whole = "#{sent} · #{hit_label}#{rest}"
      clock, left = run_clock(p, elapsed)
      return "#{whole}#{clock}" if width.nil? || clock.empty?
      labels = ["#{whole}#{clock}", "#{whole}#{left}"]
      labels << "#{sent}#{rest}#{clock}" << "#{sent}#{rest}#{left}" unless run_selective?
      room = {count_label_room(width), whole.size}.max
      labels.find { |label| label.size <= room } || whole
    end

    # {` · 12s, ~38s left`, ` · ~38s left`}: how long the run has been out and, at its average
    # pace so far, how long it has to go. Empty for the first seconds, which a short run ends
    # within, and no estimate before the first answer or past `RUN_CLOCK_MAX`.
    private def run_clock(p : Fuzz::Progress?, elapsed : Time::Span) : {String, String}
      secs = elapsed.total_seconds
      return {"", ""} if secs < RUN_CLOCK_AFTER
      clock = " · #{Fmt.clock(secs.to_i64)}"
      sent = p ? p.sent : 0_i64
      total = @run_total
      return {clock, clock} if total.nil? || sent <= 0 || sent >= total || @stop_requested
      to_go = secs * (total - sent) / sent
      return {clock, clock} if to_go > RUN_CLOCK_MAX
      left = "~#{Fmt.clock(to_go.ceil.to_i64)} left"
      {"#{clock}, #{left}", " · #{left}"}
    end

    RUN_CLOCK_AFTER = 3
    # 1000 hours. A brute-force total can put the estimate past what an Int64 of seconds holds.
    RUN_CLOCK_MAX = 3_600_000

    # ` · group 3 of 10` while a grouped sweep runs: the group that is out now.
    private def group_chip(p : Fuzz::Progress?) : String
      return "" unless size = @run_group_size
      at = Fuzz.group_of(p ? p.sent : 0_i64, size)
      return " · group #{at}" unless total = @run_total
      last = -(-total // size)
      " · group #{{at, last}.min} of #{last}"
    end

    # ` · N err`, standing beside the hit count. The completion toast names the errors once
    # and the next keypress replaces it; after that a run where most sends failed read
    # `5000 sent · 0 hit`.
    private def error_chip : String
      (n = failed_count) > 0 ? " · #{n} err" : ""
    end

    # Where the RESULTS count starts on the card's top border: past ` RESULTS `.
    COUNT_LABEL_X = 11

    # What the count may take of a border `width` wide that still has to hold DIST and MATCH.
    private def count_label_room(width : Int32) : Int32
      width - COUNT_LABEL_X - 2 - Frame.badge_text("DIST").size - Frame.badge_text("MATCH").size
    end

    # The finished label at its longest that still leaves the DIST and MATCH badges their room:
    # whole, then without the key that re-runs (which leaves the sort chip its room too), then
    # without the ending chip, then without the `/total` as well. `rule changed` goes last, and
    # only for a lit MATCH.
    private def fit_count_label(width : Int32?, mid : String, tail : String) : String
      sent = "#{sent_of_total} sent#{mid}"
      rule = rules_changed? ? " · #{RULE_CHANGED}" : ""
      keyed = "#{sent}#{rule}#{rule_key_hint}#{ending_chip}#{tail}"
      return keyed unless width
      room = count_label_room(width)
      return keyed if !rule.empty? && keyed.size <= room - Frame.badge_text(sort_chip).size
      full = "#{sent}#{rule}#{ending_chip}#{tail}"
      return full if full.size <= room
      no_ending = "#{sent}#{rule}#{tail}"
      return no_ending if no_ending.size <= room
      rule = "" if @matched_only && "#{result_count} sent#{mid}#{rule}#{tail}".size > room
      "#{result_count} sent#{mid}#{rule}#{tail}"
    end

    # COUNT_LABEL_X clears the " RESULTS " title; the trailing space keeps the count off the
    # hairline that resumes after it (`╭─ RESULTS 0 sent · 0 hit────` read as one glued token).
    private def draw_count_label(screen : Screen, rect : Rect, count : String) : Nil
      x = rect.x + COUNT_LABEL_X
      screen.text(x, rect.y, "#{count} ", Theme.muted, Theme.bg)
      return unless rules_changed? && (at = count.index(RULE_CHANGED))
      screen.text(x + at, rect.y, RULE_CHANGED, Theme.yellow, Theme.bg)
    end

    RULE_CHANGED = "rule changed"

    # ` · ^R to apply` behind `rule changed`, or "" when no key runs the sweep.
    private def rule_key_hint : String
      return "" unless rules_changed?
      key = (reg = @registry) ? Shortcut.guide(reg, "fuzz.run").try(&.compact) : "^R"
      key ? " · #{key} to apply" : ""
    end

    # `5/12` for a run that ended short of its plan, `12` for one that sent it all (or had no
    # known total) — the running label's `5/12`, kept once it stops. Without it a ^X at 5 of 12
    # read, once the toast was gone, exactly like a complete 5-payload run.
    private def sent_of_total : String
      sent = result_count
      total = @run_total
      total && sent < total ? "#{sent}/#{total}" : sent.to_s
    end

    # How the run ENDED, standing on the border for every ending but a clean one. The toast
    # says `(stopped)` / `(request budget exhausted — partial run)` once and the next keypress
    # replaces it; `condition_met` already has its `stop #N` chip, so it adds a word only for a
    # saved run that carries no stop row. Spelled from `Fuzz::Terminal`'s durable labels.
    private def ending_chip : String
      case @run_status
      when "", "done", "running" then ""
      when "condition_met"       then @run_stop_idx ? "" : " · condition met"
      else                            " · #{@run_status.tr("_", " ")}"
      end
    end

    private def render_no_results(screen : Screen, inner : Rect, body_focused : Bool, menu : Shortcut::Menu?) : Nil
      if @matched_only && !@results.empty?
        # The lens hid every row the pane holds: no hit, or hits the display window has let go.
        # The setup checklist drew here, over a run that had results.
        screen.text(inner.x + 1, inner.y, matched_empty_line, Theme.muted, Theme.bg, width: {inner.w - 2, 0}.max)
        return
      end
      # No column header over an empty list: it is a legend for a table that is not drawn, and
      # it sat directly on the onboarding card's roof. The card takes the whole interior
      # instead. `results_row_at` already refuses every click here (it bounds-checks against
      # `sorted_results.size`), so dropping the row cannot desynchronise the hit-test.
      keys = TrafficEmptyState::FuzzKeys.new(@registry, menu, @focus, pane_insert?(@focus), body_focused && !@chain_focused)
      TrafficEmptyState.render(screen, inner, variant: :fuzzer_results, running: @running, fuzz_step: run_step, fuzz_keys: keys)
    end

    private def render_results(screen : Screen, rect : Rect, body_focused : Bool, menu : Shortcut::Menu?) : Nil
      focused = body_focused && @focus == :results
      return if rect.w < 2 || rect.h < 2
      Frame.card(screen, rect, "RESULTS", bg: Theme.bg, border: Frame.pane_border(focused))
      # Left: the live count. Right: keyed toggle badges (sort value · matched · dist) so
      # each results toggle's shortcut rides the border, not just the bottom hint bar.
      count = results_count_label(rect.w)
      draw_count_label(screen, rect, count)
      min_x = rect.x + 11 + count.size + 1 # badges never overwrite the count
      rx = Frame.toggle_badge(screen, rect.right - 1, rect.y, min_x, "DIST", @show_dist)
      rx = Frame.toggle_badge(screen, rx, rect.y, min_x, "MATCH", @matched_only)
      Frame.toggle_badge(screen, rx, rect.y, min_x, sort_chip, false) # sort: a value chip, never lit
      inner = rect.inset(1, 1)
      view = sorted_results
      @sel = @sel.clamp(0, {view.size - 1, 0}.max)
      adjust_scroll(inner.h, view.size)
      return render_no_results(screen, inner, body_focused, menu) if view.empty?
      # Grouped, the first column is the cluster's size (`▸×12`, `▾` when open) and a member's
      # index is indented under it, so the column is two cells wider.
      # Three lead cells: the cursor `▎`, the hit `✓`, a gap — see render_result_row.
      group_head = @run_group_size ? "group".ljust(GROUP_COL_W) : ""
      header = "   #{(@grouped ? "×N" : "#").ljust(index_width)}#{group_head}payload                 status  len      words   time"
      if (extract_cols = view.first?.try(&.extractors)) && !extract_cols.empty?
        header = "#{header}#{" " * (TIME_COL_W - 4)}#{extract_cells(extract_cols.map(&.label.upcase))}"
      end
      screen.text(inner.x, inner.y, header, Theme.muted, Theme.bg, width: inner.w)
      rows_h = {inner.h - 1, 0}.max
      @results_last_h = rows_h
      (0...rows_h).each do |i|
        ri = @scroll + i
        break if ri >= view.size
        render_result_row(screen, inner, inner.y + 1 + i, view[ri], ri == @sel, @grouped ? @group_lines[ri]? : nil)
      end
      # Gauge rides the rows region (below the header row), so its track lines up with
      # what @scroll actually windows.
      Frame.scroll_gauge(screen, Rect.new(inner.x, inner.y + 1, inner.w, rows_h), view.size, @scroll, focused, native_click: true) do |pos|
        select_result_row(pos.row)
        @scroll = pos.top
      end
    end

    # ` · N shapes` while the list is grouped — the one place the cluster count stands.
    private def shapes_chip : String
      return "" unless @grouped
      n = @clusters.size
      " · #{Gori.plural(n, "shape")}#{overflow_chip}"
    end

    # Rows past `Clusters::MAX_CLUSTERS` distinct shapes are in no cluster, so no grouped row
    # lists them; say how many, and how many of them were hits, rather than let them vanish.
    private def overflow_chip : String
      return "" unless @clusters.truncated?
      hits = @clusters.overflow_matched
      " · #{@clusters.overflow_rows} ungrouped#{@run_selective && hits > 0 ? " (#{Gori.plural(hits, "hit")})" : ""}"
    end

    STOP_ROW_MARK = "stop row"

    # The ` · stop #N` chip for a run's stop row (issue #1270), or "" when it has none — ONE
    # spelling for the RESULTS border, the run picker and the load status line.
    def self.stop_chip(idx : Int64?) : String
      idx ? " · stop ##{idx}" : ""
    end

    # Is `r` the result this run's `stop_on` tripped on? By index against the RUN's record, not
    # `r.stop_hit?`: an `after_matches` stop trips on a plain match, several in-flight rows can
    # meet the condition after the one that fired, and a reopened row carries no flag at all.
    def stop_row?(r : Fuzz::Result) : Bool
      !@run_stop_idx.nil? && r.index == @run_stop_idx
    end

    private def render_result_row(screen : Screen, inner : Rect, y : Int32, r : Fuzz::Result, selected : Bool,
                                  group : GroupLine? = nil) : Nil
      bg = selected ? Theme.accent_bg : Theme.bg
      screen.fill(Rect.new(inner.x, y, inner.w, 1), bg) if selected
      # A cluster header is ✓ when ANY member matched, not only its representative.
      hit = @run_selective && (group && group.header ? group.cluster.matched > 0 : r.matched?)
      # The cursor and the hit mark own separate cells: one cell shared by both hid the
      # selected row's ✓, so the border's `3 hit` showed two.
      screen.cell(inner.x, y, '▎', Theme.accent, bg) if selected
      screen.cell(inner.x + 1, y, '✓', Theme.accent, bg) if hit && inner.w > 1
      payload = r.payloads.join(", ")
      line = "#{index_cell(r, group)}#{group_cell(r, group)} #{payload_cell(payload)}"
      # `width:` on BOTH of these: they used to draw unclamped, so a payload cell that
      # measured short (see payload_cell) pushed the status cell past `inner.right`, over
      # the card's right border and across the gap into the DIST sidebar.
      x = screen.text(inner.x + 3, y, line, selected ? Theme.text_bright : Theme.text, bg,
        width: {inner.right - (inner.x + 3), 0}.max)
      sc = r.status.try(&.to_s) || (r.error ? "ERR" : "—")
      x = screen.text(x + 1, y, sc.ljust(7), status_color(r), bg, width: {inner.right - (x + 1), 0}.max)
      # A send that never got a response has no length/words/duration worth showing — the
      # reason does. `cli/output.cr:fuzz_row_text` already appends `r.error` per row; the
      # TUI used to drop it entirely, so a scope/sandbox refusal read as a bare "ERR".
      #
      # Every remaining-width clamp below is floored at 0, NOT 1: once `x` reaches
      # `inner.right` there are no columns left to spend, and a floor of 1 kept painting one
      # cell per call PAST the card's border — which is how an over-wide payload leaked into
      # the DIST sidebar. `Screen#text` returns immediately on a width of 0, so 0 is a clean
      # no-draw and the gRPC `x2` chain no-ops instead of cascading.
      # The row this run's `stop_on` tripped on (issue #1270). A word, not a glyph: the
      # candidates are East-Asian-ambiguous width and shear a CJK terminal. Ahead of an error
      # or chain note, whose text runs to the border and would clip a trailing marker.
      stop = stop_row?(r)
      if err = r.error
        screen.text(x, y, stop ? "#{STOP_ROW_MARK} · #{err}" : err, Theme.red, bg, width: {inner.right - x, 0}.max)
      elsif r.chain_error
        # The send succeeded, but this row is not the request the operator declared: a `¦chain`
        # did not run so its payload went out RAW, or a schema-known gRPC field's declaration
        # could not hold the payload so that field kept the capture's own value. Flag it in the
        # list (the detail request pane names which, and why) so neither is invisible among
        # clean rows. #567/H3 Finding 1; the gRPC half is #843.
        note = "⚠ payload not as declared"
        screen.text(x, y, stop ? "#{STOP_ROW_MARK} · #{note}" : note, Theme.yellow, bg, width: {inner.right - x, 0}.max)
      else
        line = "#{Fmt.size(r.length).ljust(8)} #{r.words.to_s.ljust(7)} #{Fmt.dur(r.duration_us)}"
        if values = r.extracts
          line = "#{line.ljust(17 + TIME_COL_W)}#{extract_cells(values.map { |v| Gori::DisplayColumns.display_safe(v) })}"
        end
        # Compact per-row markers — the detail panes carry the full story; here they flag a SHORT
        # capture (so the size/words to the left aren't read as the whole response) and a
        # `--retries` re-send, so a scan of the list catches both. Built from the row's own flags,
        # not the CLI classifier: the TUI has no CLI dependency.
        line += "  ⚠ incomplete" if r.incomplete?
        line += "  ⟳ ×#{r.resent_count}" if r.resent?
        line += "  #{STOP_ROW_MARK}" if stop
        line += range_note(group)
        line += window_note(group)
        # For a gRPC target the h2 `:status` to the left is 200 by definition; THIS is the
        # call's real outcome. Only rendered when the response carried it, so a non-gRPC row
        # is unchanged — same fields `cli/output.cr:fuzz_row_text` already renders.
        if gs = r.grpc_status
          x2 = screen.text(x, y, line, selected ? Theme.text : Theme.muted, bg, width: {inner.right - x, 0}.max)
          gline = " grpc #{gs} #{Proxy::H2::Grpc.status_name(gs)}#{r.grpc_message ? " · #{r.grpc_message}" : ""}"
          screen.text(x2, y, gline, gs == 0 ? Theme.green : Theme.red, bg, width: {inner.right - x2, 0}.max)
        else
          screen.text(x, y, line, selected ? Theme.text : Theme.muted, bg, width: {inner.right - x, 0}.max)
        end
      end
    end

    # The extractor cells (#1592) after `time`, one per column, each cut to its width — the
    # configured column's, else `DisplayColumns::DEFAULT_WIDTH`. A reopened run whose extractors
    # differ from the tab's current list still lines up: only the WIDTH comes from the tab.
    private def extract_cells(cells : Array(String)) : String
      String.build do |io|
        cells.each_with_index do |cell, i|
          w = @extractor_columns[i]?.try { |c| Gori::DisplayColumns.width_of(c) } || Gori::DisplayColumns::DEFAULT_WIDTH
          cut = Screen.fit(cell, w)
          io << ' ' << cut << " " * {w - Screen.draw_width(cut), 0}.max
        end
      end
    end

    # On a grouped header: how far the cluster's members spread around the one row shown for
    # them. A shape groups answers that are built alike, so a member that took 5 s among
    # 12 ms ones, or came back longer, sat folded behind the representative's numbers.
    # Length when the two ends print differently; time when the slowest is at least twice
    # the fastest and 100 ms apart, since no two round trips are equal. ASCII `..`: a dash
    # is ambiguous-width on a CJK terminal.
    private def range_note(group : GroupLine?) : String
      return "" unless group && group.header
      c = group.cluster
      lo, hi = Fmt.size(c.length_min), Fmt.size(c.length_max)
      note = lo == hi ? "" : "  len #{lo}..#{hi}"
      if c.duration_max >= c.duration_min * 2 && c.duration_max - c.duration_min >= 100_000
        note += "  time #{Fmt.dur(c.duration_min)}..#{Fmt.dur(c.duration_max)}"
      end
      note
    end

    # On a grouped header whose cluster outgrew the display window: how many of its members
    # the window still lists, so an open `▾×5000` over three rows does not read as complete.
    private def window_note(group : GroupLine?) : String
      return "" unless group && group.header
      # Against what the lens lists: the members in the window are hits only under matched-only.
      total = @matched_only ? group.cluster.matched : group.cluster.count
      return "" unless group.in_window < total
      "  #{group.in_window}/#{total} in window"
    end

    # The first column: the row's index, or grouped (#1351) the cluster size on a header row
    # (`▸×12` folded, `▾×12` open) and the index indented beneath it on a member row.
    private def index_cell(r : Fuzz::Result, group : GroupLine?) : String
      w = index_width
      return r.index.to_s.ljust(w) unless @grouped
      return "  #{r.index}".ljust(w) unless group && group.header
      glyph = @expanded.includes?(group.cluster.id) ? '▾' : '▸'
      "#{glyph}×#{group.cluster.count}".ljust(w)
    end

    # `group` and a gap, wide enough for five digits.
    GROUP_COL_W = 6

    # Which group of a grouped sweep the row went out in, after its index. Blank on a header
    # that stands for a whole shape, whose members came from several.
    private def group_cell(r : Fuzz::Result, line : GroupLine?) : String
      return "" unless size = @run_group_size
      text = line && line.header ? "" : Fuzz.group_of(r.index, size).to_s
      " #{text.ljust(GROUP_COL_W - 1)}"
    end

    # The first column's width: four cells (six grouped), or what the run's highest index
    # needs. A fixed four put every cell after it a column off its header from row 10,000.
    private def index_width : Int32
      {4, result_count.to_s.size}.max + (@grouped ? 2 : 0)
    end

    # RESULTS under a matched-only lens that leaves nothing to list.
    private def matched_empty_line : String
      key = (reg = @registry) ? Hotkeys.expand(reg, "{fuzz.matched}") : "m"
      hits = @run_selective ? matched_count : 0_i64
      what = hits > 0 ? "#{Gori.plural(hits, "hit")} outside the #{retained_result_count} rows shown" : "no matched rows"
      "#{what} · #{key} shows all results"
    end

    # The payload cell, exactly PAYLOAD_COL_W display COLUMNS wide — never `String#size`.
    # A Hangul payload is one char but TWO columns per char, so `payload.size > 22` read
    # false at 44 columns and `ljust(22)` then padded a cell already at double its budget:
    # the row ran 22 columns long, pushing every cell to its right over the RESULTS border
    # and into the DIST sidebar. `column_for` is the exact inverse of `draw_width` at
    # cluster boundaries, so the cut lands on a boundary and no wide glyph is split; the
    # pad is the COLUMN shortfall, which is why the ellipsis branch pads too (a cut that
    # stops short of a wide glyph leaves one column to make up).
    private def payload_cell(payload : String) : String
      w = Screen.draw_width(payload)
      return "#{payload}#{" " * (PAYLOAD_COL_W - w)}" if w <= PAYLOAD_COL_W
      cut = payload[0, Screen.column_for(payload, PAYLOAD_COL_W - 1)]
      "#{cut}…#{" " * (PAYLOAD_COL_W - 1 - Screen.draw_width(cut))}"
    end

    private def status_color(r : Fuzz::Result) : Color
      return Theme.red if r.error
      Theme.status_color(r.status)
    end

    # ── DIST sidebar — result distribution at a glance ───────────────────────────
    # Status bars + Len/Words/Time sparkline histograms over ALL @results (NOT the
    # matched/sort-filtered view) so the outlier you're filtering out still shows and
    # the picture stays stable while you re-sort. Read-only; data cached on @results_rev.
    # @results is the display window, so past it the title says how many rows that is.

    private def render_dist(screen : Screen, rect : Rect, focused : Bool = false) : Nil
      return if rect.w < 2 || rect.h < 2
      title = results_windowed? ? "DIST · last #{retained_result_count}" : "DIST"
      Frame.card(screen, rect, title, bg: Theme.bg, border: Frame.pane_border(focused))
      inner = rect.inset(1, 1)
      return if inner.empty?
      if @results.empty?
        # A LINE, not the card. DIST sits beside the RESULTS pane, which is already drawing the
        # `fuzzer_results` card — the same variant here put "no results yet · ^O payload sets ·
        # ^R run" on screen twice, side by side, in a sidebar too narrow to render anything but
        # the medium fallback anyway.
        screen.text(inner.x + 1, inner.y, @running ? "sampling…" : "no results yet",
          Theme.muted, Theme.bg, width: {inner.w - 2, 0}.max)
        return
      end
      d = dist_data(inner.w)
      # Reserve 6 rows for the 3 spark sections when the pane is tall; else status takes all.
      status_limit = inner.h >= 8 ? {inner.bottom - 6, inner.y + 1}.max : inner.bottom
      y = render_dist_status(screen, inner, inner.y, status_limit, d)
      y = render_dist_spark(screen, inner, y, "len", d.len_hist, Fmt.size(d.len_min), Fmt.size(d.len_max)) if y + 2 <= inner.bottom
      y = render_dist_spark(screen, inner, y, "wrd", d.words_hist, d.words_min.to_s, d.words_max.to_s) if y + 2 <= inner.bottom
      render_dist_spark(screen, inner, y, "tim", d.time_hist, Fmt.dur(d.time_min), Fmt.dur(d.time_max)) if y + 2 <= inner.bottom
    end

    private def render_dist_status(screen, inner : Rect, y0 : Int32, limit : Int32, d : DistData) : Int32
      rows_budget = {limit - y0, 1}.max
      groups = dist_status_groups(d, rows_budget)
      return y0 if groups.empty?
      total = d.codes.sum(&.[1]) + d.err
      maxc = groups.max_of?(&.[1]) || 1
      label_w = 4             # "200 " / "5xx " / "ERR "
      num_w = total.to_s.size # right-aligned count column; result retention is unbounded
      bar_w = {inner.w - label_w - num_w - 1, 1}.max
      y = y0
      groups.each_with_index do |(label, count, code), i|
        break if y >= limit
        if i == rows_budget - 1 && groups.size > rows_budget
          screen.text(inner.x, y, "+#{groups.size - i} more", Theme.muted, Theme.bg, width: inner.w)
          return y + 1
        end
        col = code ? Theme.status_color(code) : Theme.red # ERR (nil) → red; resolved LIVE
        screen.text(inner.x, y, label.ljust(label_w), col, Theme.bg)
        screen.text(inner.x + label_w, y, Spark.bar(count, maxc, bar_w), col, Theme.bg)
        screen.text(inner.x + label_w + bar_w + 1, y, count.to_s.rjust(num_w), Theme.muted, Theme.bg, width: num_w)
        y += 1
      end
      y
    end

    # Distinct codes when they fit (a lone 500 keeps its own red bar — max signal);
    # otherwise collapse to classes 2xx/3xx/4xx/5xx (+ ERR for status-nil rows).
    private def dist_status_groups(d : DistData, budget : Int32) : Array({String, Int32, Int32?})
      n = d.codes.size + (d.err > 0 ? 1 : 0)
      out = [] of {String, Int32, Int32?}
      if n <= {budget, STATUS_MAX_ROWS}.min
        d.codes.each { |(s, c)| out << {s.to_s, c, s.as(Int32?)} }
      else
        cls = Hash(Int32, Int32).new(0)
        d.codes.each { |(s, c)| cls[s // 100] += c }
        cls.to_a.sort_by!(&.[0]).each { |(k, c)| out << {"#{k}xx", c, (k * 100).as(Int32?)} }
      end
      out << {"ERR", d.err, nil.as(Int32?)} if d.err > 0
      out
    end

    private def render_dist_spark(screen, inner : Rect, y : Int32, label : String,
                                  hist : Array(Int32), lo_s : String, hi_s : String) : Int32
      screen.text(inner.x, y, "#{label} #{lo_s} … #{hi_s}", Theme.muted, Theme.bg, width: inner.w)
      screen.text(inner.x, y + 1, Spark.line(hist), Theme.text, Theme.bg, width: inner.w)
      y + 2
    end

    # Aggregate @results into the DIST view, cached on {@results_rev, pane width}. NOT
    # keyed on Theme.revision — DistData bakes no Color (resolved live at draw); NOT on
    # @matched_only/@sort — the distribution is intentionally over the full result set.
    private def dist_data(w : Int32) : DistData
      c = @dist_cache
      return c if c && @dist_cache_rev == @results_rev && @dist_cache_w == w
      @dist_cache_rev = @results_rev
      @dist_cache_w = w
      @dist_cache = build_dist(w)
    end

    private def build_dist(w : Int32) : DistData
      codes = Hash(Int32, Int32).new(0)
      err = 0
      lens = @dist_lens; lens.clear
      words = @dist_words; words.clear
      times = @dist_times; times.clear
      @results.each do |r|
        if s = r.status
          codes[s] += 1
          lens << r.length # response rows only — keep error 0-rows out of len/wrd spikes
          words << r.words
        else
          err += 1
        end
        times << r.duration_us # every row: a timeout's latency IS the signal
      end
      lh, lmin, lmax = hist_bounds64(lens, w)
      wh, wmin, wmax = hist_bounds32(words, w)
      th, tmin, tmax = hist_bounds64(times, w)
      DistData.new(
        codes: codes.to_a.sort_by!(&.[0]), err: err,
        len_hist: lh, len_min: lmin, len_max: lmax,
        words_hist: wh, words_min: wmin, words_max: wmax,
        time_hist: th, time_min: tmin, time_max: tmax,
      )
    end

    # Histogram + {min, max} for a dimension in a SINGLE min/max scan whose result is fed to
    # Spark.histogram so it doesn't re-scan for bounds — replacing the old three passes per
    # dimension (histogram's own min/max scan + an explicit `.min?` + `.max?`). Empty → zeros,
    # matching the old `(values.min? || 0)` / `(values.max? || 0)`; the passed bounds are the
    # array's own min/max, so the binning is byte-identical.
    private def hist_bounds64(values : Array(Int64), w : Int32) : {Array(Int32), Int64, Int64}
      return {Spark.histogram(values, w), 0_i64, 0_i64} if values.empty?
      lo = hi = values.unsafe_fetch(0)
      values.each do |v|
        lo = v if v < lo
        hi = v if v > hi
      end
      {Spark.histogram(values, w, min: lo.to_f, max: hi.to_f), lo, hi}
    end

    private def hist_bounds32(values : Array(Int32), w : Int32) : {Array(Int32), Int32, Int32}
      return {Spark.histogram(values, w), 0, 0} if values.empty?
      lo = hi = values.unsafe_fetch(0)
      values.each do |v|
        lo = v if v < lo
        hi = v if v > hi
      end
      {Spark.histogram(values, w, min: lo.to_f, max: hi.to_f), lo, hi}
    end

    # The same list-viewport derivation the other lists run, with the column header taken out
    # of the height first: `h` is the card's whole interior and row 0 of it is the header, so
    # only `h - 1` rows scroll — the SAME `rows_h` render_results then loops over.
    #
    # `count` is passed in rather than read here because the caller already holds `view` —
    # `sorted_results`, the SORTED and (with `m`) MATCHED-ONLY projection the draw loop walks.
    # `@results.size` would be the wrong number the moment either toggle is on.
    private def adjust_scroll(h : Int32, count : Int32) : Nil
      @scroll = Viewport.scroll_to_show(@sel, @scroll, {h - 1, 0}.max, count)
    end

    private def render_detail(screen : Screen, rect : Rect, focused : Bool) : Nil
      r = selected_result
      unless r
        @focus = :results
        return
      end
      Frame.card(screen, rect, "RESULT ##{r.index}", bg: Theme.bg, border: Frame.pane_border(focused))
      panes = detail_panes
      @detail_pane = :request unless panes.includes?(@detail_pane) # decode may have dropped a pane
      render_detail_chips(screen, rect, panes)
      inner = rect.inset(1, 1)
      lines = detail_lines(r)
      notes, message = detail_styled(r, lines)
      sync_detail_source
      # `styled_at` is COLOUR ONLY — its span texts concatenate back to the same `lines[li]` the
      # pane addresses, which is what lets the caret, the selection band and the wrap layout be
      # measured on the plain line while the draw paints the coloured one. A row the overlay has
      # no entry for falls back to the plain text in `Theme.text`, exactly as before.
      @detail_read.render(screen, inner, focused && detail_navigable?,
        styled_at: ->(li : Int32) do
          if li < notes.size
            notes[li]
          elsif li - notes.size < message.total
            message.line_at(li - notes.size)
          else
            Highlight::Line{Highlight::Span.new(lines[li]? || "", Theme.text)}
          end
        end)
    end

    # The detail sub-panes in order: REQUEST → RESPONSE → decoded-protocol panes (each
    # present only when the open result carries it). Mirrors the History detail strip.
    private def detail_panes : Array(Symbol)
      panes = [:request, :response]
      panes << :saml if @d_saml
      panes << :jwt unless @d_jwts.empty?
      panes << :graphql if @d_graphql
      panes << :params if @d_form
      panes
    end

    # The pane chips on the RESULT detail top border — one per pane the result carries,
    # the active one lit. Starts right of the "RESULT ##" title; stops before the edge.
    private def render_detail_chips(screen : Screen, rect : Rect, panes : Array(Symbol)) : Nil
      x = rect.x + 14
      panes.each do |pane|
        label = " #{detail_pane_label(pane)} "
        break if x + label.size >= rect.right - 1
        active = pane == @detail_pane
        x = screen.text(x, rect.y, label, active ? Theme.text_bright : Theme.muted,
          active ? Theme.accent_bg : Theme.bg) + 1
      end
    end

    private def detail_pane_label(pane : Symbol) : String
      case pane
      when :saml    then "saml"
      when :jwt     then @d_jwts.size > 1 ? "jwt (#{@d_jwts.size})" : "jwt"
      when :graphql then "graphql"
      when :params  then "params"
      when :request then "request"
      else               "response"
      end
    end

    # Keyed on `stop_row?` too: a row becomes the stop row when its run finishes, after its
    # lines may already be cached, and the key is what makes the note appear (issue #1270).
    private def detail_lines(r : Fuzz::Result) : Array(String)
      key = {@detail_pane, r.index, stop_row?(r)}
      if (c = @detail_lines_cache) && @detail_lines_key == key
        return c
      end
      notes = [] of String
      lines =
        case @detail_pane
        when :saml    then saml_detail_lines
        when :jwt     then jwt_detail_lines
        when :graphql then graphql_detail_lines
        when :params  then form_detail_lines
        when :request then detail_request_lines(r, notes)
        else               detail_response_lines(r, notes)
        end
      if @detail_pane.in?(:request, :response)
        # Both message panes open on the stop row's note, whichever one the operator left
        # selected: the list marker says WHICH row, this says what it means once opened.
        # Every extractor's value (#1592), whole rather than cut to its column, above the
        # response it came out of.
        if @detail_pane == :response
          r.extract_pairs.reverse_each do |(e, v)|
            notes.unshift("(#{e.label}: #{v ? Gori::DisplayColumns.display_safe(v) : "no match"})")
          end
        end
        notes.unshift("(the run's stop_on tripped on this result — it ended the run)") if stop_row?(r)
        lines = notes + lines
      end
      @detail_lines_cache = lines
      @detail_lines_key = key
      @detail_note_count = notes.size
      lines
    end

    # Syntax-highlighted overlay for the detail `lines`, cached in lockstep with the
    # plain @detail_lines_cache (+ theme revision). Request/response panes go through the
    # full message highlighter; the decoded panes style per line with their body kind.
    # 1:1 with `lines`, so the plain strings still drive the gutter/cursor/selection.
    #
    # The message panes' leading notes (`@detail_note_count`, set with the lines) are styled as
    # plain text and kept OUT of the message highlighter, which reads line 0 as the start line —
    # a note there used to take the start line's colour and push the real request/status line
    # down into header styling.
    #
    # A body line is styled when it is drawn: a 90,000-line response held the tab for 100 ms and
    # 100 MB when the whole of it was.
    private def detail_styled(r : Fuzz::Result, lines : Array(String)) : {Array(Highlight::Line), Highlight::Windowed}
      key = {@detail_pane, r.index, stop_row?(r)}
      if (c = @detail_styled_cache) && @detail_styled_key == key && @detail_styled_rev == Theme.revision
        return c
      end
      n = @detail_pane.in?(:request, :response) ? @detail_note_count.clamp(0, lines.size) : 0
      notes = lines[0, n].map { |ln| Highlight.body_styled(ln, :text) }
      message = lines[n..]
      styled =
        case @detail_pane
        when :request  then Highlight.from_lines_windowed(message, request: true, env_tokens: true)
        when :response then Highlight.from_lines_windowed(message, request: false)
        when :graphql  then styled_body(lines, :graphql)
        when :jwt      then styled_body(lines, :json)
        when :saml     then styled_body(lines, :xml)
        else                styled_body(lines, :text)
        end
      @detail_styled_cache = {notes, styled}
      @detail_styled_key = key
      @detail_styled_rev = Theme.revision
      {notes, styled}
    end

    private def styled_body(lines : Array(String), kind : Symbol) : Highlight::Windowed
      Highlight::Windowed.new([] of Highlight::Line, Highlight::BodyLines.from_array(lines), kind)
    end

    # The wire request for a result, WITH its provenance — what the detail pane shows and
    # what "Send to Repeater" hands over (see FuzzerController#selected_repeater_seed), so
    # the two can never disagree, and neither can pass a reconstruction off as evidence.
    #
    # `reconstructed: false` means `bytes` is the exact octets the engine put on the socket
    # (`Result#request` = `Job#bytes`), retained under the run's keep_bodies policy.
    # `reconstructed: true` means nothing kept them and they were re-derived here.
    #
    # `chain_withheld: true` adds a second caveat on top of the first: the row's template holds
    # a `¦chain` step that RUNS A COMMAND, this rebuild did not run it (#818 — redrawing a row
    # is not a send), and the value shown is therefore the payload before that step. It is not
    # covered by `Result#chain_error`, which reports what happened on the WIRE — where the hook
    # ran fine — so without carrying it here the pane would show untransformed bytes, with a
    # Content-Length computed to match them, and say nothing.
    record ResultRequest, bytes : Bytes, reconstructed : Bool, chain_withheld : Bool = false,
      display_omitted : Bool = false

    # The one sentence every surface uses for a reconstruction — kept next to the record so
    # the detail pane, the copy buffer and the Repeater seed cannot word it differently, and
    # deliberately shaped like the response pane's "(response not retained — …)" note, which
    # sits beside it and would otherwise imply by contrast that the request pane is real.
    def self.reconstruction_note(keep_bodies : Symbol) : String
      "(reconstructed from the template — this row's request was not retained; keep_bodies: #{keep_bodies})"
    end

    # What the two detail panes say for a row the BOUNDED DISPLAY dropped. Deliberately NOT
    # phrased as "not retained": `FuzzerResultWindow` projects a row past its 64 MiB ceiling
    # down to metrics, and the run kept every byte — they are in the spool, and in the archive
    # once ⇧E has run. One definition per pane, because the request half was already written
    # out twice (the detail pane and the seed note the Repeater/Comparer carry) and a third
    # copy is how the two come to word one fact differently.
    def self.display_omitted_request_note : String
      "(request unavailable in the bounded display — exact fields remain in the saved archive)"
    end

    # A grouped header drawn from its cluster's representative after the display window let
    # that row go (#1351). Neither "not retained" nor "in the archive": the pane cannot know
    # which, since the cluster keeps the row's metrics and never its bytes.
    def self.outside_window_note(index : Int64) : String
      "(result ##{index} has left the bounded display window — → lists this cluster's members still in it; a saved run keeps every row)"
    end

    def self.display_omitted_response_note : String
      "(response unavailable in the bounded display — exact bytes remain in the saved archive)"
    end

    # The second half of that sentence, for a rebuild whose template runs a command. Separate
    # from `reconstruction_note` because it is a DIFFERENT fact — not "these bytes were not
    # kept" but "these bytes are missing a step" — and because a row can be a reconstruction
    # without one.
    def self.withheld_hook_note : String
      "(a ¦chain step runs a command and was NOT re-run for this rebuild — the value below is " \
      "the payload before it; the wire got the transformed one)"
    end

    # `Result#request` is the byte-exact request the engine sent. When it wasn't retained
    # (:none, or :matched and this row missed — the TUI default, so this is EVERY
    # non-matching row) re-render the run's frozen template: env-expanded as sent, so a
    # post-run edit to the live buffer can't truncate/garble it, and now through the SAME
    # two steps the generator applied — the per-position `¦chain` transform and the
    # Content-Length sync (`Fuzz::Generator#emit`). Without those the pane showed a 31-byte
    # body under the template's `Content-Length: 12`, a combination no socket ever carried
    # and the single most consequential header to get wrong on a fuzzing surface.
    #
    # It is still a reconstruction, not evidence: a payload the engine sent through a set
    # processor, a run whose template the buffer no longer matches, or anything the frozen
    # template does not capture can still differ. Hence the flag — closeness is the
    # consolation, saying so is the fix.
    def result_request(r : Fuzz::Result) : ResultRequest
      if result_display_truncated?(r)
        return ResultRequest.new(Bytes.empty, false, false, true)
      end
      if sent = r.request
        return ResultRequest.new(sent, false)
      end
      tmpl = run_template
      # A gRPC field run splices through the COMPOSITE, whose position space is the template's
      # `§…§` plus the named fields — so the chain pass, the value vector and the splice all have
      # to go through it. Handing the base `Template` a vector that long renders the capture with
      # the extra payloads appended past the last segment (`Template#render_spans` writes
      # `@segments[k + 1]?`, which is nil past the end): a body no socket carried, under a
      # Content-Length resynced to cover it, shown in the detail pane and seeded into Repeater.
      # ONE read, so the chain pass and the splice below cannot come to disagree about which
      # shape this row was rendered through.
      grpc = @run_grpc_fields
      # Values only — the reason a chain didn't run is already carried on the row
      # (r.chain_error), surfaced by detail_request_lines below.
      #
      # `run_hooks: false`: this is a RECONSTRUCTION for the pane, re-derived every time a row
      # is selected, and since #818 a `¦chain` step can be an `exec:` — the operator's own
      # command. The engine already ran it once, on the send this row records; re-running it to
      # redraw the row would fire a side effect for a request that is over. The composite takes
      # the same flag, so a gRPC field run is withheld on exactly the same terms (#851).
      #
      # The step is withheld and the value shown UNTRANSFORMED, which is a second caveat on top
      # of "not retained" and has to be carried as one: `r.chain_error` cannot cover it (on the
      # wire the hook ran fine), and `Fuzz::ContentLength.sync` below then measures the header
      # against these shorter bytes. Without `chain_withheld` the pane — and `Send to Repeater`
      # and the Comparer slot, which take these bytes — would show a coherent-looking request
      # that no socket carried and say nothing.
      payloads = (grpc || tmpl).apply_chains(r.payloads, Decoder.shared_registry, run_hooks: false)
      withheld = reconstruction_withholds_hook?
      # The same last transform the generator applied, off the SAME decision object — see
      # `@run_auto_encode`. `r.position` is the Sniper discriminator the generator used
      # (`Job#position`): only the substituted position was encoded, the rest kept their
      # template defaults.
      payloads = (@run_auto_encode || Fuzz::AutoEncode.none).apply(payloads, r.position)
      raw, spans = grpc ? grpc.render_spans(payloads)[0..1] : tmpl.render_spans(payloads)
      sync, add, _ = run_policy
      # With the spans, as `Generator#emit` does: a payload that wrote its own framing kept it.
      raw = Fuzz::ContentLength.sync_at(raw, add, Fuzz::Generator.substituted(spans, r.position))[0] if sync
      # AFTER the Content-Length pass, the order `Generator#emit` uses and for its reason: the
      # reframe is size-preserving, so it can neither invalidate the CL just written nor move a
      # byte. Skipped when THAT run did not reframe (`@run_reframe_grpc`), which is the common case.
      raw = Fuzz::GrpcVerdict.reframe(raw) if @run_reframe_grpc
      ResultRequest.new(raw, true, withheld)
    end

    # The frozen {update_cl, add_cl_when_missing, keep_bodies} of the run that produced
    # @results, falling back to the live config for a view whose results predate the freeze.
    private def run_policy : {Bool, Bool, Symbol}
      @run_policy || {@config.update_content_length?, true,
                      @matcher.keep_bodies}
    end

    # The provenance note for `r`, or nil when its request is retained evidence. Public: the
    # controller stamps it on the Repeater seed so "Send to Repeater" carries the same caveat
    # the detail pane shows.
    def result_request_note(r : Fuzz::Result) : String?
      if result_display_truncated?(r)
        return outside_window?(r) ? FuzzerView.outside_window_note(r.index) : FuzzerView.display_omitted_request_note
      end
      return nil unless r.request.nil?
      note = FuzzerView.reconstruction_note(run_policy[2])
      # Carried on the SEED and the Comparer chip too, not only in the detail pane: those two
      # hand the bytes to another tab, where nothing else would say the transform is missing.
      # Asked of the TEMPLATE, not by building the request — this is a label path (the chip in
      # `fuzzer_controller`), and `repeater_seed_for` already calls `result_request` beside it.
      note += " #{FuzzerView.withheld_hook_note}" if reconstruction_withholds_hook?
      note
    end

    # Whether rebuilding a row would leave a `¦chain` hook out (#818). A property of the run's
    # frozen template, so both the note above and `result_request` below read it from one place
    # and cannot disagree about a caveat one of them prints.
    # Asked of the COMPOSITE when the run swept gRPC fields: a field position carries an
    # ordinary `¦chain`, so asking only the base template would answer "nothing withheld" for a
    # run whose every chain lives on a field — and the pane would then omit the note while
    # `result_request` was in fact withholding the step (#843 × #851).
    private def reconstruction_withholds_hook? : Bool
      (@run_grpc_fields || run_template).runs_commands?(Decoder.shared_registry)
    end

    # The template a rebuild renders through: the run's frozen one, or the live buffer before a
    # run has frozen anything. Named because three callers now need exactly this fallback.
    private def run_template : Fuzz::Template
      @run_template || begin
        text = @editor.wire_text
        expanded = String.new(Env.expand_wire(text, splice: Fuzz::Template.literal_splice(text)))
        # A splice the run would refuse is drawn as the operator wrote it rather than misplaced.
        if Fuzz::Plan.env_splice_refusal(text, expanded, ->(frag : String) { Env.expand(frag) })
          expanded = String.new(Env.normalize_wire(text))
        end
        Fuzz::Template.parse(expanded, field_framed?)
      end
    end

    # Bytes only — for callers that have already accounted for provenance (the decode strip,
    # which only needs a shape to parse). Never use this where the bytes are shown or resent.
    def result_request_bytes(r : Fuzz::Result) : Bytes
      result_request(r).bytes
    end

    # The message lines, with every note about them unshifted onto `notes` instead — see
    # `detail_styled` for why the two are kept apart.
    private def detail_request_lines(r : Fuzz::Result, notes : Array(String)) : Array(String)
      req = result_request(r)
      if req.display_omitted
        notes << (outside_window?(r) ? FuzzerView.outside_window_note(r.index) : FuzzerView.display_omitted_request_note)
        return [] of String
      end
      lines = String.new(req.bytes).scrub.split('\n').map(&.rstrip('\r'))
      notes.unshift(FuzzerView.reconstruction_note(run_policy[2])) if req.reconstructed
      notes.unshift(FuzzerView.withheld_hook_note) if req.chain_withheld
      # This pane already SHOWS what actually went out for a row whose `¦chain` did not run, or
      # whose gRPC field declaration could not hold the payload (result_request replays the same
      # passes the engine did). Say WHY, so the operator doesn't read those bytes as the request
      # they declared. The reason names itself — `chain '…' step '…' failed` vs `field role: …`
      # — so the prefix stays neutral. #567/H3 Finding 1; the gRPC half is #843.
      if ce = r.chain_error
        notes.unshift("(payload not as declared: #{ce})")
      end
      # The `--retries` config re-sent this request after a network error (DISTINCT from a
      # keep-alive re-send) — a note here because it qualifies the REQUEST that went out, and
      # the raw bytes above give no hint that they were sent more than once.
      if r.resent?
        notes.unshift("(re-sent #{r.resent_count}× after a network error — --retries)")
      end
      lines
    end

    private def detail_response_lines(r : Fuzz::Result, notes : Array(String)) : Array(String)
      # The send failed, so there is no response to retain — say THAT, not the retention
      # policy. Fuzz::Engine builds a refused/failed Result with an empty head (engine.cr,
      # the scope/sandbox path), and Matcher#present returns nil for it under every
      # keep_bodies setting, so this branch is the only place the reason can surface. FIRST,
      # ahead of the display check below: a row can be both (a payload big enough to project
      # is still a payload that can fail to send), and why it failed outranks where its bytes
      # went.
      if err = r.error
        notes << "(send failed: #{err})"
        return [] of String
      end
      # The DISPLAY window dropped this row's bytes, the run did not — the third answer this
      # pane did not have. `FuzzerResultWindow` projects a row over its 64 MiB ceiling to
      # metrics only while the archive still holds every byte, so reporting it as "not
      # retained by this run" tells the operator the evidence does not exist at the moment ⇧E
      # is about to save it. `detail_request_lines` has always drawn the distinction
      # (`ResultRequest#display_omitted`); this pane read a nil `head` as the retention policy.
      if result_display_truncated?(r)
        notes << (outside_window?(r) ? FuzzerView.outside_window_note(r.index) : FuzzerView.display_omitted_response_note)
        return [] of String
      end
      head = r.head
      unless head
        notes << "(response not retained by this run)"
        return [] of String
      end
      # `Result#body` is retained in its captured wire form. Read the response pane through
      # the same decoded-entity seam as the Fuzzer matcher, at the same output ceiling, so the
      # body on screen agrees with the row's decoded length/word/line metrics without changing
      # the evidence kept on the result.
      body = Entity.bytes(head, r.body, Proxy::Codec::Body::CAPTURE_READ_MAX)
      lines = String.new(head).scrub.split('\n').map(&.rstrip('\r'))
      # The head carries its own terminator, so the split already ends in two blanks; the body
      # gets ONE separator, as History's drill-in draws it (#1433).
      while lines.last? == ""
        lines.pop
      end
      if body && !body.empty?
        lines << ""
        lines.concat(String.new(body).scrub.split('\n').map(&.rstrip('\r')))
      end
      # The captured response was cut short (origin closed early, a read deadline fired, or the
      # capture ceiling stopped the read), so what is shown above is a FRAGMENT. Flagged from the
      # row's own flags, not the CLI classifier — the TUI has no CLI dependency — keeping the
      # timeout distinction the operator needs to tell "raise the deadline" from "origin closed".
      if r.incomplete?
        notes.unshift(r.timed_out? ? "(incomplete — the read deadline expired; the response is truncated)" : "(incomplete — the response is truncated)")
      end
      lines
    end

    # --- decoded-protocol detail panes (plain text, like the request/response panes) ---
    private def saml_detail_lines : Array(String)
      doc = @d_saml || return [] of String
      lines = ["▸ #{Saml.summary(doc)}", ""]
      lines.concat(Saml.pretty_xml(doc.xml).scrub.split('\n').map(&.rstrip('\r')))
      lines
    end

    private def jwt_detail_lines : Array(String)
      lines = [] of String
      shown = Fmt.token_previews(@d_jwts.map(&.token))
      @d_jwts.each_with_index do |f, i|
        lines << "" if i > 0
        brief = f.brief
        lines << (brief ? "▸ #{f.location} · #{brief}" : "▸ #{f.location}")
        lines << shown[i][0]
        lines << ""
        lines.concat(f.decoded.scrub.split('\n'))
      end
      lines
    end

    private def graphql_detail_lines : Array(String)
      op = @d_graphql || return [] of String
      Graphql.display(op).scrub.split('\n')
    end

    private def form_detail_lines : Array(String)
      fields = @d_form || return [] of String
      lines = ["▸ #{Gori.plural(fields.size, "field")}", ""]
      fields.each do |f|
        tag = f.source == :query ? "?" : " "
        note = f.note
        lines << "#{tag} #{f.name} = #{note ? "(#{note})" : f.value}"
      end
      lines
    end

    # --- clicks --------------------------------------------------------------
    # Mouse: place the TEMPLATE editor caret at a click, in the rect render draws the
    # editor in (`template_editor_rect`), so the caret lands where the click points.
    def template_click_to_cursor(rect : Rect, mx : Int32, my : Int32) : Nil
      inner = template_editor_rect(rect) || return
      commit_chain_pane if @chain_focused # a click outside the ^Q modal commits + dismisses it
      template_insert? ? @editor.click_to_cursor(inner, mx, my) : @template_read.click(@editor, inner, mx, my)
    end

    # Mouse DRAG in the TEMPLATE pane — extend the selection to the pointer. Each mode is
    # extended through the selection model that owns it (INS: the editor's own anchor; READ:
    # `@template_read`), the same split the Repeater's request pane draws.
    def template_drag_to_cursor(rect : Rect, mx : Int32, my : Int32) : Nil
      inner = template_editor_rect(rect) || return
      if template_insert?
        @editor.click_to_cursor(inner, mx, my, selecting: true)
      else
        @template_read.click(@editor, inner, mx, my, selecting: true)
      end
    end

    # Mouse DOUBLE-CLICK in the TEMPLATE pane — select the word under the pointer.
    def template_select_word(rect : Rect, mx : Int32, my : Int32) : Bool
      inner = template_editor_rect(rect) || return false
      template_insert? ? @editor.select_word_at(inner, mx, my) : @template_read.select_word(@editor, inner, mx, my)
    end

    # The template editor's content rect inside `rect` (the card's 1-cell inset), one
    # derivation so click, drag and double-click cannot land on three slightly different rects.
    private def template_editor_rect(rect : Rect) : Rect?
      template_card_rect(rect).try(&.inset(1, 1))
    end

    # The TEMPLATE card within body `rect`: `stack_rects`' middle band → `render_top`'s left
    # half. nil before a load or when the body has no room under TARGET.
    private def template_card_rect(rect : Rect) : Rect?
      return nil unless @loaded
      _, top, _ = stack_rects(rect)
      return nil if top.h <= 0
      Rect.new(top.x, top.y, {(top.w - 1) // 2, 1}.max, top.h)
    end

    # Mouse: the sorted-view result index under a click in the RESULTS pane, or nil
    # (outside the pane, on the header row, or past the last populated row). Mirrors
    # render_results' 1-cell inset → header row → @scroll+i row math.
    def results_row_at(rect : Rect, mx : Int32, my : Int32) : Int32?
      results = results_rect(rect)
      return nil if results.nil? || results.empty? || !results.contains?(mx, my)
      inner = results.inset(1, 1)
      i = my - (inner.y + 1) # rows start one line below the header
      return nil if i < 0 || i >= {inner.h - 1, 0}.max
      ri = @scroll + i
      ri < sorted_results.size ? ri : nil
    end

    # The row a click on the scroll gauge asks for. The gauge rides the frame's right hairline,
    # one column outside the list rect, so the row hit-test cannot answer it — and `@scroll`
    # here is DERIVED from the selection, so the answer is a selection.
    def results_gauge_row(rect : Rect, mx : Int32, my : Int32) : Int32?
      return nil unless pane = results_rect(rect)
      inner = pane.inset(1, 1)
      return nil if inner.h <= 1
      # Rows region, below the header — the band the draw hands the gauge.
      Frame.scroll_gauge_row(Rect.new(inner.x, inner.y + 1, inner.w, inner.h - 1),
        sorted_results.size, mx, my)
    end

    # The RESULTS pane rect within body `rect`: `stack_rects`' bottom band minus
    # render_bottom's DIST sidebar. nil when the layout leaves no room. Backs results_row_at
    # hit-testing.
    private def results_rect(rect : Rect) : Rect?
      return nil unless @loaded
      # render_bottom hands the whole band to RESULT DETAIL when `@focus == :detail`, so
      # RESULTS is not on screen at all — and this rect backs `results_chrome_hit`, which
      # `FuzzerController#handle_click` consults FIRST. Ungated, a click on the detail card's
      # own top border in the badge zone toggled DIST/MATCH/sort *and* kicked the operator
      # out of the detail via `focus_pane(:results)`. With `@show_dist` on, the two rects do
      # not even share a right edge — this one is `dist_width` narrower than the card drawn.
      return nil if @focus == :detail
      _, _, bottom = stack_rects(rect)
      return nil if bottom.h <= 0
      vw = @show_dist ? dist_width(bottom.w) : 0
      rw = vw > 0 ? bottom.w - vw - 1 : bottom.w
      Rect.new(bottom.x, bottom.y, rw, bottom.h)
    end

    # Hit-test RESULTS border badges (v:DIST / m:MATCH / o:sort). Geometry matches
    # render_results: count text at x+11, badges right-chained from right_edge with
    # min_x past the count. Miss → nil (caller falls through to row select).
    def results_chrome_hit(rect : Rect, mx : Int32, my : Int32) : Symbol?
      return nil unless pane = results_rect(rect)
      return nil if pane.w < 2 || my != pane.y
      min_x = pane.x + 11 + results_count_label(pane.w).size + 1
      Frame.right_badge_hit(mx, my, pane.y, pane.right - 1, min_x, [
        {:dist, "DIST"},
        {:match, "MATCH"},
        {:sort, sort_chip},
      ] of {Symbol, String})
    end

    # Hit-test the TEMPLATE border chrome (RUN, READ/INS). Geometry mirrors
    # render_template. Miss → nil (caller falls through to caret/focus).
    def template_chrome_hit(rect : Rect, mx : Int32, my : Int32) : Symbol?
      left = template_card_rect(rect) || return nil
      return nil if left.w < 2 || my != left.y
      label = template_label
      min_x = left.x + label.size + 4
      right_edge = left.right - 1
      badges = [{:run, "RUN"}] of {Symbol, String}
      if hit = Frame.right_badge_hit(mx, my, left.y, right_edge, min_x, badges)
        return hit
      end
      mode_edge = Frame.right_badge_edge(right_edge, min_x, badges)
      Frame.mode_badge_hit(mx, my, left.y, mode_edge, min_x, template_insert? || @chain_focused) ? :mode : nil
    end

    # `SNI` is a MARKER, not a control — nothing happens when it is clicked. It is hit-tested
    # anyway so it can answer `nil` for itself: without this the mode chip's rect still covered
    # those cells and a press on them flipped insert mode.
    #
    # Hit-test the TARGET border READ/INS chip. Geometry matches render_target through the
    # shared `target_sni_x`.
    def target_chrome_hit(rect : Rect, mx : Int32, my : Int32) : Symbol?
      return nil unless @loaded
      target_h = {rect.h, target_card_h}.min
      return nil if target_h < 2 || my != rect.y
      if sni_x = target_sni_x(rect)
        return nil if mx >= sni_x && mx < sni_x + SNI_BADGE.size
      end
      Frame.mode_badge_hit(mx, my, rect.y, rect.right - 1, rect.x + 8, target_insert?) ? :mode : nil
    end

    # Where the SNI marker sits, or nil when there is no override or no room for one. The ONE
    # place that geometry lives, so render and the hit-test cannot disagree about it.
    private def target_sni_x(rect : Rect) : Int32?
      return nil if @sni.strip.empty?
      edge = rect.right - 1
      mode = Frame.mode_badge_label(target_insert?)
      edge -= mode.size if edge - mode.size >= rect.x + 8 # the mode chip's own stop
      x = edge - SNI_BADGE.size
      x >= rect.x + 9 ? x : nil # one column clear of the card title
    end

    def pane_at(rect : Rect, mx : Int32, my : Int32) : Symbol?
      return nil unless @loaded && rect.contains?(mx, my)
      target, top, bottom = stack_rects(rect)
      return :target if target.contains?(mx, my)
      return nil if top.h <= 0
      if my < top.bottom
        half = {(top.w - 1) // 2, 1}.max
        mx < top.x + half ? :template : :config
      elsif @focus == :detail
        :detail
      else
        vw = @show_dist ? dist_width(bottom.w) : 0
        vw > 0 && mx >= bottom.x + bottom.w - vw ? nil : :results # read-only DIST sidebar → no-op
      end
    end
  end
end
