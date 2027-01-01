require "./screen"
require "./theme"
require "./frame"
require "./drill_in"
require "./query_suggest"
require "./suggest_popup"
require "./traffic_empty_state"
require "../settings"
require "./highlight"
require "./reflect_marks"
require "./hex_view"
require "./gutter"
require "./reveal"
require "../url"
require "./fmt"
require "./flow_status"
require "./read_cursor"
require "./wrap"
require "./viewport"
require "./copy_menu"
require "../redact/policy"
require "../hotkeys"
require "./preview_split"
require "./note_detail_overlay"
require "./line_edit"
require "../store"
require "../display_columns"
require "../repeater/flow_request"
require "../ql"
require "../scope"
require "../proxy/h2/frame"
require "../proxy/h3/frame"
require "../proxy/h2/grpc"
require "../proxy/codec/body"
require "../entity"
require "./protobuf_tree"
require "../plural"
require "./project_marks"
require "./history_view/copy"
require "./history_view/reflected"

module Gori::Tui
  # The History tab — gori's home. A plain, append-only log of captured flows
  # (no queue/ranking, P8). A QL bar (`/`) filters the list; analysis is by query
  # (pull), with field/value suggestions while typing. Also owns the detail view.
  class HistoryView
    @registry : Verb::Registry? = nil
    include QueryBarEdit  # ⌃/⌥←→ word motion, Home/End, Delete, ⌥⌫ on the `/` bar
    include DrillIn::Host # the rail/detail split, its render, and the step-key labels

    # `QueryBarEdit`'s hooks. Every edit and caret move re-syncs the dropdown to the token under
    # the caret; the list reloads on the controller's debounce, not here.
    def query_edited : Nil
      sync_popup
    end

    def query_caret_moved : Nil
      sync_popup
    end

    def query_left : Nil
      popup_close
    end

    # `list_split` only — the focus half (PreviewPane) is two-way and this preview is not.
    include PreviewSplit

    PAGE = 1000
    # Hard cap on rows held in memory. The initial load is PAGE; live capture
    # then appends, but never past MAX_ROWS — the oldest are dropped from the
    # window (in TRIM_SLACK batches so the id index is rebuilt amortized, not per
    # flow). A cursor on the live tail keeps one PAGE (`window_max`): the rest is for
    # one parked on a flow that new captures push down. This keeps a long high-traffic
    # session's footprint bounded; the authoritative history still lives in SQLite
    # (reload/QL re-query it).
    MAX_ROWS = 5000
    # Width the Colormarker `strip` column costs the fixed left block when armed: one colour
    # cell plus a one-column gap. See render_list_body.
    STRIP_W    =   2
    TRIM_SLACK = 512
    # How far past MAX_ROWS the window may grow while the PREVIEW pane holds a following
    # cursor (`preview_held?`), as a multiple of it. See `trim_window`.
    PREVIEW_HOLD_GROWTH = 2
    # The list's TIME span (value plus its one-column gap): `MM-DD HH:MM:SS`, or the bare
    # `HH:MM:SS` a narrow pane falls back to. See `compact_time?`.
    TIME_W       = 15
    TIME_SHORT_W =  9
    # HOST+PATH are held this many cells before the right cluster is granted any, and the
    # built-in cluster (STA SRC TYPE SIZE DUR, each with its gap) needs BUILTIN_CLUSTER_W.
    # 30 is a readable host plus a path that shows more than its first segment (#1376).
    HOST_PATH_MIN     = 30
    BUILTIN_CLUSTER_W = 30
    # Maximum retained answers per optional column, including filtered pages.
    COL_CACHE_MAX = 4096
    # Cap on h2 frames / WS messages loaded into a detail view. A long-lived WS
    # (100k+ messages) or a heavily-multiplexed h2 connection would otherwise
    # materialize the whole log (objects + payloads + built lines) on detail-open.
    # We load the MOST RECENT this-many (so a live tail keeps updating) and show an
    # "older not loaded" note; the raw frames remain whole in SQLite.
    DETAIL_LOG_CAP = 10_000
    # Styled body lines retained across preview renders. The preview body itself is capped,
    # but a newline-heavy body can still hold tens of thousands of lines; keep a useful
    # scrolling window without turning syntax highlighting into an unbounded second copy.
    PREVIEW_STYLED_CACHE_CAP = 512
    # Tab-completion offers exactly what `QL.field_cond` implements — no more, no less. It used
    # to say that by keeping a hand-written copy, which is how `flag:` (a field with no store
    # behind it — Store#flags_for is a stub) came to head the list while `url:` (real and
    # working) was missing from it. It is now THE list, read from `QL::FIELDS`, so the drift the
    # spec below was written to catch cannot happen at all.
    QL_FIELDS  = QL::FIELDS
    METHOD_VAL = %w[GET POST PUT DELETE PATCH HEAD OPTIONS QUERY]
    # Discoverability hints for the QL filter. Both are GENERATED from the field pool and the
    # grammar's own operator list (`QuerySuggest`) rather than written out here: as prose they
    # drifted from `QL_FIELDS` and from each other — this pair listed `AND OR NOT` and never `-`,
    # while Intercept's listed both — so an operator looking for "everything EXCEPT" found nothing
    # on the two surfaces most likely to be asked the question.
    #
    # The idle bar says only `/ filter`: the grammar is named the moment `/` opens, where it is
    # read, rather than on every frame after it is learned. QUERY_HINT sits on the suggestion
    # row at that cold start (editing, nothing to Tab-complete yet).
    QUERY_HINT = QuerySuggest.cold_hint(help_key: true)
    # The editing bar's label. A constant because `render_query_popup` has to line the dropdown
    # up under the token, which means knowing exactly how far the query text is indented.
    QUERY_PREFIX = "filter › "
    # The highlighter's field vocabulary. `QL.known_field?`, not `QL_FIELDS.includes?`: the pool
    # is what Tab OFFERS and is a strict subset of what QL accepts, so testing against it would
    # paint `res.body:` — which compiles perfectly — as a typo.
    QL_KNOWN = ->(f : String, op : Char) { QL.known_field?(f, regex: op == '~') }

    getter rows : Array(Store::FlowRow)
    getter? follow : Bool
    # The newest flow id on screen the last time the list was drawn while following. Rows
    # above it arrived with follow off and are the `⌁follow +N` count. An id rather than a
    # running tally, so a filtered or reloaded list counts only the new rows it actually holds.
    @seen_id : Int64? = nil
    getter? querying : Bool
    getter query : String
    property reload_handler : Proc(Store, Nil)? = nil
    property host_suggest_handler : Proc(String, Nil)? = nil
    # Whether this process still relays the flow's WebSocket (#1630): `Proxy::WS::Live`, a hash
    # lookup, asked only for a WS row on screen and the open drill-in. Injected by the shell.
    property ws_open : Proc(Int64, Bool) = ->(_id : Int64) { false }
    # True while the space menu, a family card, the palette, a picker or a modal floats over
    # this list (`Host#list_cursor_held?`). Follow then stops moving the cursor: rows still
    # land, but the highlight keeps its flow, because every verb resolves its target when it
    # RUNS and the operator chose it when the card opened. A capture landing under an open
    # `space` used to put `H`, `d`, `>` `r` and `^P` Send to Repeater on the new flow. `@follow`
    # stays on, so the first capture after the card closes snaps back to the tail. Injected by
    # the shell, like `ws_open`. The preview pane holding focus is the view's own hold
    # (`preview_held?`), kept apart because it is not brief — see `trim_window`.
    property cursor_hold : Proc(Bool) = -> { false }
    # Whether History is the tab on screen. The preview hold (`preview_held?`) applies only
    # then: off-tab, nobody is reading the preview, so a following list keeps following the
    # tail. Injected by the shell; a bare view (specs, tools) counts as shown.
    property tab_active : Proc(Bool) = -> { true }
    getter? searching : Bool = false
    # `searching?` is the controller's truth (it guards the capture flush and the deferred
    # click); `searching_shown?` is what the bar and the empty list PAINT. A search that
    # finishes inside SEARCHING_GRACE — every coalesced capture reload on a small project —
    # never reaches the screen, so the chips do not blink on each 250 ms refresh.
    getter? searching_shown : Bool = false
    @searching_since : Time::Instant? = nil
    getter search_error : String? = nil
    @applied_search : SearchIdentity? = nil # the search that produced the rows on screen
    @filter_deferred = false
    @host_suggest_dirty = false
    @host_suggest_refresh_at = Time.instant
    @host_suggest_pending = false
    @suggestions_pending = false
    # When the open detail last read its flow, and whether a refresh since was skipped for the
    # pause an open event stream waits between re-reads (`refresh_detail`).
    @detail_read_at = Time.instant
    @detail_stale = false
    # An `:updated` event named the open flow since it was read (`only_frames_grow?`).
    @detail_updated = false
    @popup_requested = false
    # The detail body's read caret (mirrors RepeaterView#resp_cursor) — the pane's own
    # position, which the wrap walkers move in visual rows.
    getter detail_read : ReadCursor

    def initialize(@max_rows : Int32 = MAX_ROWS, @trim_slack : Int32 = TRIM_SLACK)
      # Display order follows Settings.history_list_order: newest-first (id DESC) or
      # oldest-first (id ASC). index_of binary-searches the matching direction.
      @rows = [] of Store::FlowRow
      @rows_newest_first = Settings.history_newest_first?
      @rank = nil.as(Store::Rank?)
      @rows_rank = nil.as(Store::Rank?)
      @show_duration = true
      @show_ttfb = false
      @selected = 0
      @scroll = 0
      @follow = true
      # Multi-select marks (#442), keyed by FLOW ID rather than row index: the list
      # reloads, re-sorts and re-filters constantly (the cursor itself is already
      # id-anchored across a reload — see `prev_id` in #reload), so an index-keyed set
      # would silently retarget on the next data_version tick. A mark whose flow falls
      # out of the current filter/window stays marked (marked_hidden_count reports it);
      # a mark whose flow is gone simply fails to resolve at the verb.
      @marks = Marks(Int64).new
      # Each mark's capture time. Before V39 `flows.id` had no AUTOINCREMENT, so after a peer
      # cleared History the next capture took id 1 again — and a bare id mark moved onto it,
      # where Delete would destroy a flow nobody marked. Kept as defence in depth now that ids
      # are never reissued. See `prune_reused_marks`.
      @mark_stamps = {} of Int64 => Int64
      @marks_seen_max = nil.as(Int64?) # `prune_reused_marks`' last MAX(id)
      @filter_dirty = false            # a filtered view needs a coalesced reload after draining
      # What a filtered refresh can extend instead of re-running the question (`refresh_filtered`):
      # the request the rows on screen answer, with the newest flow id that answer had certainly
      # seen and the identity it was asked under. `@inc_prepared` is the one in flight, promoted
      # by `apply_search`. `@inc_updated` holds the flows whose answers moved since; `@inc_full`
      # says a change arrived that no flow event describes (a peer, a delete), which only the
      # whole question answers.
      @inc_prepared = nil.as({SearchRequest, Int64, SearchIdentity}?)
      @inc_base = nil.as({SearchRequest, Int64, SearchIdentity}?)
      @inc_capped = false
      @inc_updated = Set(Int64).new
      @inc_full = false
      @flow_changes = nil.as(Store::FlowChanges?) # as of the last `unannounced_change?`
      @last_filter_flush = nil.as(Time::Instant?) # debounce clock for flush_filter (nil ⇒ first flush is immediate)
      @query = ""
      @qcx = 0
      @preedit = ""
      @querying = false
      @query_note = nil.as(String?) # why an active filter is empty when it's INVALID (not just no-match)
      # Weak back-pointer for host: Tab suggestions (set on every reload). Nil until
      # the first reload — suggestions simply skip the host pool then.
      @suggest_store = nil.as(Store?)
      @host_suggest_prefix = nil.as(String?) # cache key (downcase prefix)
      @host_suggest_values = [] of String
      # The `↓` completion dropdown. Closed until asked for — see `SuggestPopup`.
      @popup = SuggestPopup.new
      # User-defined columns (#819) and the values they have already been asked for.
      #
      # Keyed by `{id, created_at, state}`, and every part of that is load-bearing.
      #
      # NOT id alone: `flows.id` was a REUSABLE rowid before V39, so a `history clear` (or
      # deleting the newest flow) restarted numbering and the next capture landed on an id this
      # memo may still be holding — which would paint one flow's extracted values on a different flow's row, the
      # one failure a display column must never have. The capture instant settles it: a reused
      # rowid belongs to a flow recorded later.
      #
      # And `state`, because it is the ONLY thing that changes a flow's bytes after it is first
      # drawn: a Pending row has no response yet, and its answer stops being provisional the
      # moment one lands. Keying on it means a Pending row is cached like any other and simply
      # re-extracted once under its new key — where refusing to cache Pending at all re-read the
      # top of the list, which during live capture is exactly where the Pending rows are, on
      # every single frame.
      #
      # The memo is what makes P8 hold here: a value is computed the first time its row is drawn
      # and never again, so scrolling costs one read per newly visible row rather than a
      # re-extract of the whole screenful every frame.
      @columns = Gori::DisplayColumns::Prepared.new([] of Store::DisplayColumn)
      @col_values = {} of {Int64, Int64, Store::FlowState} => Array(String)
      # The CACHE column's classified signal per row (#1247), memoised on the SAME key and for
      # the SAME reason as `@col_values`: `cache:` is read from `response_head`, which the light
      # `FlowRow` projection does not carry, so an on-screen row's head is fetched once and the
      # result kept. Only visible rows reach it (P8), and a `head_only` fetch never pulls a body.
      @cache_memo = {} of {Int64, Int64, Store::FlowState} => Gori::CacheStatus::Signal
      # TTFB per row, on the same terms: `ttfb_us` sits behind the body BLOBs. Keyed by the status
      # as well, since an open stream has its first byte while still Pending.
      @ttfb_memo = {} of {Int64, Int64, Store::FlowState, Int32?} => Int64?
      # The store the row bytes are read from. Set by HistoryController on the render path,
      # beside `refresh_preview` — the list itself never opens one.
      @col_store = nil.as(Store?)
      @live_counts = {} of Int64 => Int32?
      @scope = nil.as(Scope?)
      # The active VIEW (#776) — a named QL query ANDed over the bar, the way the `s` scope lens
      # is. Nil until `set_view`, exactly like @scope: every construction site outside
      # HistoryController leaves it nil, which keeps the whole feature a no-op for the existing
      # History specs. `SavedViews.all_view` is "no view" spelled as a view, so nil and All mean
      # the same thing to every reader here.
      @view = nil.as(SavedViews::View?)
      # Why the view narrows nothing even though a chip says it does — a view whose query
      # compiles to EMPTY (a peer's edit, a hand-edited settings.json). Kept apart from
      # @query_note so a broken view is not reported as a broken filter bar.
      @view_broken = false
      # The hide-static lens (#1239). False until HistoryController reads the project's key.
      @hide_static = false
      # Why an ACTIVE view came back empty, when the reason is something the operator can act on
      # rather than "no flows matched". Computed in `reload` (which has the store) and read by
      # the empty state (which does not).
      @view_note = nil.as(String?)
      # Does the project hold NO flows at all? Read only on the empty-result path, and it is
      # what keeps the first-run card reachable now that a fresh project opens with a default
      # view on — see the empty-state branch.
      @no_flows = false
      # Colormarker (the row-colour lens). Nil until `set_colormarker` — every construction
      # site outside HistoryController leaves it nil, which is what makes the whole feature a
      # no-op for the existing History specs (no swatch column, no tint, byte-identical render).
      @colormarker = nil.as(Colormarker?)
      # Per-row answers, keyed by FLOW ID like @marks and for the same reason: the list
      # reloads, re-sorts and re-filters constantly, so an index-keyed memo would retarget.
      # Dropped wholesale whenever the engine's revision moves — see `color_for`.
      @color_memo = {} of Int64 => Store::ColorRule?
      # The three per-row strings the list builds from a row's own fields, memoized on those
      # fields: a timestamp is parsed, localised and strftime'd, a Content-Type is split,
      # stripped and downcased twice, and an absolute-form target is sliced — per row, per
      # frame, for values that do not change between frames. Keyed on the VALUE (capture second,
      # the header, the flow id for a target that is immutable per flow), never on the row
      # object, so a row whose response lands later (its Content-Type goes from nil to a
      # value) reads the new answer. Cleared on size like `@color_memo`; `@mime_memo` is
      # bounded by the number of distinct Content-Types and capped for a hostile origin.
      @time_memo = {} of Int64 => String
      @short_time_memo = {} of Int64 => String # the date-less TIME a narrow pane draws
      @mime_memo = {} of String => String
      @path_memo = {} of Int64 => String
      # SIZE and DUR join them on the same argument, and they are the two that cost the most:
      # `Fmt.size`/`Fmt.dur` pick a unit, divide into a Float64, round and interpolate — two
      # fresh Strings per row per frame, which on a 50-row list was 42% of everything the row
      # loop allocated. Keyed on the VALUE for the same reason the three above are: a pending
      # row draws `—` and reads the real answer the moment its response lands.
      @size_memo = {} of Int64 => String
      @dur_memo = {} of Int64 => String
      @color_rev = 0_u64
      @detail = nil.as(Store::FlowDetail?)
      # How many FROZEN copies of the open flow exist (#1038) — the detail's marker, which
      # says "a frozen copy exists", never that this flow is immutable. Read on open and
      # after a freeze made from this detail; a peer's freeze shows on the next open.
      @detail_frozen = 0
      @detail_ws = nil.as(Array(Store::WsMessage)?)
      @ws_message_lines = nil.as(Array(Highlight::Line)?)
      @ws_message_theme = Theme.revision
      @detail_frames = nil.as(Array(Store::H2Frame)?)
      @detail_ws_total = 0 # full message count (≥ loaded; drives the "older not loaded" note)
      @detail_frames_total = 0
      # The MESSAGES pane narrowed to the messages matching this ^F needle (#1588), or nil for
      # the whole window. Applied in SQL with the QL `ws:` term's own per-message predicate, so
      # the narrowed list reaches messages older than DETAIL_LOG_CAP. While narrowed,
      # @detail_ws_total counts the MATCHES and @ws_narrow_of the whole socket.
      @ws_narrow = nil.as(String?)
      @ws_narrow_of = 0
      @last_search = "" # the last non-empty ^F query — what a narrow takes
      # The request as the client sent it, when the operator edited it at Intercept (#1378) or a
      # Match&Replace rule changed it (#1589) — the ORIGINAL pane — and the response as the
      # origin sent it before a rule or an Intercept edit changed it, ORIGINAL RESP. {head, body}; nil for every flow
      # nothing changed, so the pane is not offered. `@detail_rewrite_note` names the rules.
      @detail_original = nil.as({Bytes, Bytes?}?)
      @detail_original_resp = nil.as({Bytes, Bytes?}?)
      @detail_rewrite_note = nil.as(String?)
      # The interim 1xx responses the origin sent before the final one (`Store::Interims`) —
      # the INTERIM pane. nil for every flow that had none, so the pane is not offered.
      @detail_interims = nil.as(Store::Interims?)
      @detail_sse = false # response is a text/event-stream → offer the EVENTS pane
      # Decoded protocol projections, parsed once per opened flow (no DB table) — each
      # drives an optional detail pane like EVENTS. nil/empty ⇒ the pane isn't offered.
      @detail_saml = nil.as(Saml::Doc?)      # SAMLRequest/Response → SAML pane
      @detail_jwts = [] of Jwt::Found        # located JWTs → JWT pane
      @detail_graphql = nil.as(Graphql::Op?) # GraphQL operation → GRAPHQL pane
      # …and the operations a 101 flow carries in its FRAMES (graphql-transport-ws /
      # subscriptions-transport-ws). A subscription's document never touches a request body,
      # so the same pane has to be fed from the transcript for a WebSocket flow.
      @detail_graphql_ws = [] of GraphqlWs::Frame
      @graphql_ws_transcript = GraphqlWs::Transcript.new
      # WHICH transcript window @detail_graphql_ws / @detail_ws_proto were last built from, so
      # a 101 detail left open during a live socket re-parses only when the window actually
      # MOVED, not on every refresh poke. {-1, -1} = never built / a different flow.
      #
      # Size AND newest row id, not the size alone: `store.ws_messages(id, DETAIL_LOG_CAP)`
      # returns the LAST 10,000 rows, so past that mark the size pins at 10,000 while the
      # window's contents keep sliding — and a count-keyed cache stops invalidating for the
      # rest of the socket's life, freezing both panes on frames that have scrolled out.
      @ws_decode_key = {-1, -1_i64}
      # …and the OTHER real-time framings a transcript can carry (Socket.IO / SignalR / STOMP /
      # SockJS / Action Cable) → the WS-protocol pane. Same growing source as @detail_graphql_ws
      # above, so it shares that pane's rebuild-only-when-it-grew discipline.
      @detail_ws_proto = [] of WsProto::Frame
      @ws_subprotocols = [] of String                # the handshake's Sec-WebSocket-Protocol — a decode HINT
      @ws_proto_label = nil.as(String?)              # the chip's name for the framing, fixed once per flow
      @detail_form = nil.as(Array(FormData::Field)?) # form/multipart params → PARAMS pane
      @detail_rpc = nil.as(JsonRpc::Exchange?)       # JSON-RPC / MCP calls → RPC pane
      @detail_llm = nil.as(LlmCall::Call?)           # an LLM API call → LLM pane
      @detail_rpc_summary = nil.as({String, Bool}?)  # parsed call outcome on every detail pane
      @decoded_id = nil.as(Int64?)                   # flow the decoded panes above were parsed from (skip re-decode)
      # Scroll anchor: a (logical line, visual sub-row) pair rather than a flat visual-row
      # index — see the header of `Wrap`. @detail_scroll_sub is 0 in hex (which draws its own
      # fixed rows) and before the first frame has published a content width.
      @detail_scroll = 0
      @detail_scroll_sub = 0
      # Horizontal offset in display columns, and the OTHER half of the anchor: it is dead
      # while the pane wraps (nothing sits off to the side of a wrapped row) and
      # @detail_scroll_sub is dead while it doesn't. `Settings.wrap_lines?` picks which,
      # live, so each render branch zeroes the one it isn't using. Moved only by the caret
      # (ensure_detail_visible_x) — this pane never had an h-scroll binding, even before it
      # learned to wrap.
      @detail_xscroll = 0
      # Per-line wrap memo for the detail body, keyed by the content width below.
      @detail_wrap = {} of Int32 => Wrap::Layout
      @detail_wrap_w = -1
      # One-entry memo for the PLAIN text of a detail line — see `detail_line_text`.
      @detail_text_i = -1
      @detail_text = ""
      @detail_search_memo = Wrap::SearchMemo.new # ^F whole-line scans of the detail body
      # Split detail (request | the rest, side by side) — see `split_detail?`. `@split_room` is
      # whether the last drawn pane was wide enough, read where no rect is at hand (the open's
      # landing pane, a pane switch's scroll memory). Each side remembers its last pane, and
      # each pane its {scroll, caret line}, so the half that is not focused shows where you
      # left it and gets it back on ←/→.
      @split_room = false
      @split_left = :request
      @split_right = :response
      @split_marks = {} of Symbol => {Int32, Int32}
      @split_companion = nil.as({Symbol, DetailView}?)
      @companion_rows = nil.as({CompanionKey, Array({Wrap::Row, Highlight::Line})}?)
      @detail_pane = initial_detail_pane
      @detail_focus = :strip # :strip (chip row) | :body (caret/text) — two-level detail focus
      @search_hl = ""        # active ^F query → highlight in the detail body
      @reveal = false        # 'w' shows whitespace/CR/LF as glyphs (smuggling)
      @detail_revision = 0_i64
      @reveal_lines = nil.as(Array(String)?)
      @detail_hex_cols = HexView::COLS         # bytes per hex row, as the last frame drew them
      @detail_hex = false                      # 'x' toggles a raw hex dump of the current pane (req/resp)
      @detail_hex_bytes = nil.as(Bytes?)       # cached combined head+body for the current pane (hex source)
      @pretty = Settings.pretty_bodies_default # 'p' pretty-prints bodies (display only); pushed from the runner
      @decode_unicode = false                  # 'u' decodes JSON \u escapes for display only
      # Windowed detail content, rebuilt only when the detail/pane changes (NOT on
      # scroll or every frame). The head/notes are pre-styled; the body is kept RAW
      # and styled per VISIBLE line, so opening a multi-MiB response is instant
      # instead of tokenising 100k+ off-screen lines up front.
      @detail_cache = nil.as(DetailView?)
      # Per-visible-line styled BODY memo (keyed by absolute line index), mirroring
      # RepeaterView's @resp_styled_cache: a held/scrolling detail was re-tokenising every
      # visible body line (BodyLines#[] scrub + body_styled) on EVERY frame — spinner ticks,
      # live-capture drains, cursor moves. Dropped in lockstep with @detail_cache (drop_detail_cache).
      @detail_styled_cache = {} of Int32 => Highlight::Line
      @detail_cache_rev = Theme.revision # the theme the cached (colour-baked) head/notes were built under
      # …and the `.proto` schema the cached gRPC tree was drawn through (#823). Loading a
      # descriptor set from the Project pane must re-render the flow already on screen.
      @detail_schema_rev = Protobuf::Schemas.revision
      @detail_read = ReadCursor.new
      # The geometry the last text render actually drew with. Hit-testing reads these back
      # rather than re-deriving them: `detail_gutter_w` is fed a different total by each
      # render path (dv.total vs reveal_lines.size), so a re-derivation could key the wrap
      # memo at a width the rows were never laid out at — flushing it on every click.
      @detail_last_h = 0
      @detail_last_gw = 0
      @detail_last_cw = 0
      @list_last_h = 0 # rows the last list frame drew — the PgUp/PgDn step (list_page_rows)
      # settings:layout History Req/Res preview (list page bottom pane) — separate from full detail.
      @preview_detail = nil.as(Store::FlowDetail?)
      @preview_id = nil.as(Int64?)
      # Split preview lines, computed once per (re)fetched @preview_detail — NOT per frame.
      # A ≤64 KiB body scrub+split+array is wasteful to redo every render tick while the
      # selected flow is unchanged (which is every captured flow under live capture).
      @preview_req_lines = nil.as(Array(String)?)
      @preview_res_lines = nil.as(Array(String)?)
      # Syntax overlays mirror the full History detail while leaving the plain lines above as
      # the scroll/content authority. Heads are styled once; body lines are styled lazily and
      # memoized below so a long or minified body is not tokenized on every render tick.
      @preview_req_styled = nil.as(Highlight::Windowed?)
      @preview_res_styled = nil.as(Highlight::Windowed?)
      @preview_req_styled_cache = {} of Int32 => Highlight::Line
      @preview_res_styled_cache = {} of Int32 => Highlight::Line
      @preview_styled_rev = Theme.revision
      @preview_scroll_req = 0
      @preview_scroll_res = 0
      @preview_focus = :list # :list | :req | :res
    end

    # True when the list page should reserve a bottom Req|Res preview pane.
    def preview_enabled? : Bool
      Settings.history_preview
    end

    getter preview_focus : Symbol

    # Load/refresh the preview cache for the selected flow (no-op when preview is off).
    # Uses a capped body read (Settings.preview_body_cap+1) so selecting through the list never
    # pulls multi-MiB BLOBs from SQLite for a pane that only shows a short prefix.
    def refresh_preview(store : Store) : Nil
      return clear_preview unless preview_enabled?
      id = selected_id
      return clear_preview unless id
      if @preview_id != id
        @preview_scroll_req = 0
        @preview_scroll_res = 0
      elsif (d = @preview_detail) && d.row.created_at == selected_row.try(&.created_at) &&
            d.row.state.complete? && d.row.status != 101 && d.h2_conn_id.nil?
        # Same flow (same id AND capture time: after a peer clear a new capture reuses the id),
        # already cached, and its captured bytes are immutable (Complete,
        # non-streaming) — a data_version poke from OTHER flows committing has nothing
        # to pick up here. Skip the SQLite round-trip + body re-split every render tick
        # (mirrors refresh_detail's guard). A pending / 101 / h2 flow still re-fetches.
        return
      end
      detail = store.get_flow(id, body_max: Settings.preview_body_cap + 1)
      prev = @preview_detail
      @preview_detail = detail
      @preview_id = id
      # The guard above deliberately lets a pending / 101 / h2 flow past, because its bytes can
      # still grow — but "can grow" is not "did grow", and in the steady state (an h2 response
      # that has landed, the dominant real-traffic shape) the fetch hands back the very same
      # bytes every frame. Only the FETCH has to repeat for those flows; the derived half below
      # is a pure function of the four slices compared here, and it is the expensive half — a
      # compressed body pays a full inflate, then a scrub/split, then a highlight rebuild. So
      # compare the source bytes and keep the cached projection when nothing moved. The
      # comparison is a memcmp over at most preview_body_cap+1 bytes; the work it skips is not.
      return if detail && prev && @preview_req_lines && preview_source_unchanged?(detail, prev)
      # Split the (bounded) preview text once, here — render reads the cached arrays.
      if detail
        @preview_req_lines = preview_text_lines(detail.request_head, detail.request_body,
          decode: true, wire_size: detail.request_wire_body_size)
        @preview_res_lines = preview_text_lines(detail.response_head, detail.response_body,
          decode: true, wire_size: detail.response_wire_body_size)
      else
        @preview_req_lines = nil
        @preview_res_lines = nil
      end
      rebuild_preview_highlight
    end

    # Whether a re-fetch of the SAME flow brought back the same message bytes. Compares the
    # four slices the preview projection is built from — NOT the row, whose mutable columns
    # (state, duration, size counters) settle after the bytes do and would keep invalidating a
    # projection that is already correct.
    #
    # The wire body sizes ride along because `preview_text_lines` bakes them into the binary
    # placeholder, and the bodies here are the CAPPED preview slices: two captures of the same
    # image that differ only past the cap would otherwise keep the first one's size line.
    private def preview_source_unchanged?(a : Store::FlowDetail, b : Store::FlowDetail) : Bool
      a.request_head == b.request_head && a.request_body == b.request_body &&
        a.response_head == b.response_head && a.response_body == b.response_body &&
        a.request_wire_body_size == b.request_wire_body_size &&
        a.response_wire_body_size == b.response_wire_body_size
    end

    def clear_preview : Nil
      @preview_detail = nil
      @preview_id = nil
      @preview_req_lines = nil
      @preview_res_lines = nil
      @preview_req_styled = nil
      @preview_res_styled = nil
      @preview_req_styled_cache.clear
      @preview_res_styled_cache.clear
      @preview_styled_rev = Theme.revision
      @preview_scroll_req = 0
      @preview_scroll_res = 0
    end

    # Build the HTTP head overlays while retaining lazy body styling. `env_tokens` stays off:
    # this is captured evidence, not a request editor where `$NAME` will be substituted.
    private def rebuild_preview_highlight : Nil
      @preview_req_styled = @preview_req_lines.try do |lines|
        Highlight.from_lines_windowed(lines, request: true)
      end
      @preview_res_styled = @preview_res_lines.try do |lines|
        Highlight.from_lines_windowed(lines, request: false)
      end
      @preview_req_styled_cache.clear
      @preview_res_styled_cache.clear
      @preview_styled_rev = Theme.revision
    end

    # Highlight spans bake theme colours. A live theme change must recolour the already-cached
    # selected flow without requiring another SQLite fetch or cursor move.
    private def ensure_preview_highlight : Nil
      rebuild_preview_highlight if @preview_styled_rev != Theme.revision
    end

    # One step along list → req → res (dir > 0) or back; false off either end, so the
    # Runner's focus ring can leave for the tab bar there.
    def step_preview_focus(dir : Int32) : Bool
      order = [:list, :req, :res]
      i = order.index(@preview_focus) || 0
      ni = i + dir
      return false if ni < 0 || ni >= order.size
      @preview_focus = order[ni]
      true
    end

    def set_preview_focus(f : Symbol) : Nil
      @preview_focus = f if {:list, :req, :res}.includes?(f)
    end

    getter preview_scroll_req : Int32
    getter preview_scroll_res : Int32

    # Bounded at both ends by the projection the pane draws from: `render_preview_side` clamps
    # a COPY of the offset to `lines.size - 1` and never wrote it back, so a PageDown past the
    # end left a phantom offset that ↑ then had to walk back through before anything moved.
    def scroll_preview(delta : Int32) : Nil
      wheel_preview(@preview_focus, delta)
    end

    # Scroll ONE preview pane by name — the wheel's entry, which reads the pane under the
    # pointer without moving keyboard focus to it. `scroll_preview` is the focused-pane form.
    def wheel_preview(pane : Symbol, delta : Int32) : Nil
      case pane
      when :req then @preview_scroll_req = preview_scroll_clamp(@preview_scroll_req + delta, @preview_req_lines)
      when :res then @preview_scroll_res = preview_scroll_clamp(@preview_scroll_res + delta, @preview_res_lines)
      end
    end

    private def preview_scroll_clamp(at : Int32, lines : Array(String)?) : Int32
      at.clamp(0, {(lines.try(&.size) || 1) - 1, 0}.max)
    end

    # `list_split` — the split geometry — comes from PreviewSplit, shared with Issues/Probe.
    # The focus vocabulary above is NOT shared: this preview holds two panes (request and
    # response), so its ⇥ cycles three ways where theirs cycles two.

    # head (styled, bounded) ++ body (raw, styled lazily per visible line) ++
    # trailer (styled notes). For the WS/frames/grpc panes the whole content is in
    # `head` (bounded); only a plain request/response body uses the windowed `body`.
    private record DetailView,
      head : Array(Highlight::Line),
      body : Highlight::BodyLines,
      kind : Symbol,
      trailer : Array(Highlight::Line),
      pretty : Bool = false, # whether Pretty actually reflowed this body (drives the indicator)
      binary : Bool = false, # a binary body shown as a placeholder — reveal/pretty don't apply
      # A gRPC framing pane. `binary` too (its bytes are not text), but unlike every other
      # binary body PRETTY *does* apply here: it swaps each message payload between the
      # protobuf tree and a hex preview. Without this flag the mode strip would suppress the
      # very toggle that drives the pane.
      grpc : Bool = false,
      # A Connect `+json` stream on that pane: every payload is JSON text, so PRETTY shows
      # JSON, not a protobuf tree, and the mode strip says so.
      grpc_json : Bool = false,
      decoded_ranges : Array(Highlight::DecodedRange) = [] of Highlight::DecodedRange,
      unicode_escape_count : Int32 = 0,
      unicode_decoded : Bool = false,
      # A plain response pane's own bytes, for Reflected values: its head, and the decoded body
      # `body` was made from. nil on a request and on every derived pane.
      reflect_head : Bytes? = nil,
      source : Bytes? = nil do
      def total : Int32
        head.size + body.size + trailer.size
      end

      def line_at(i : Int32) : Highlight::Line
        return head[i] if i < head.size
        j = i - head.size
        if j < body.size
          line = Highlight.body_styled(body[j], kind)
          return line if decoded_ranges.empty?
          ranges = Highlight.decoded_ranges_for(decoded_ranges, j)
          return Highlight.emphasize(line, ranges) unless ranges.empty?
          return line
        end
        trailer[j - body.size]
      end

      # Plain text of line `i` for searching — joins head/trailer spans and returns
      # body lines raw (lazy materialise), so it never re-styles (keeps ^F cheap on a huge body).
      def line_text(i : Int32) : String
        return Highlight.plain(head[i]) if i < head.size
        j = i - head.size
        return body[j] if j < body.size
        Highlight.plain(trailer[j - body.size])
      end

      # Copy the displayed text without allocating a string per line.
      # Invalid UTF-8 still goes through the same scrubber as the screen.
      def copy_text : String
        String.build(body.bytes.size) do |io|
          head.each_with_index do |line, i|
            io << '\n' if i > 0
            line.each { |span| io << span.text }
          end
          io << '\n' unless head.empty? || body.size.zero?
          body.write_text(io)
          trailer.each_with_index do |line, i|
            io << '\n' if i > 0 || !head.empty? || body.size > 0
            line.each { |span| io << span.text }
          end
        end
      end

      # Display offsets are character offsets. On ASCII body lines they
      # equal byte offsets, so no string or lowercase copy is needed.
      # Keep longer queries on String's substring search.
      def each_match(query : String, first_only : Bool, & : Int32, Int32 ->) : Nil
        return if query.empty?
        needle = query.downcase
        length = needle.size
        total.times do |i|
          j = i - head.size
          if needle.bytesize <= 32 && 0 <= j < body.size && (raw = body.line_bytes(j)) && AsciiBytes.ascii_only?(raw)
            pos = 0
            while at = AsciiBytes.index_ci(raw, needle.to_slice, pos)
              yield i, at
              break if first_only
              pos = at + needle.bytesize
            end
          else
            line = Wrap::SearchLine.new(line_text(i))
            if first_only
              yield i, 0 if line.includes?(needle)
            else
              line.each_match(needle, length) { |start, _| yield i, start }
            end
          end
        end
      end
    end

    def set_scope(scope : Scope) : Nil
      @scope = scope
    end

    def rank : Store::Rank?
      @rank
    end

    def set_rank(rank : Store::Rank?) : Nil
      @rank = rank
      @follow = false unless rank.nil?
    end

    def duration_column? : Bool
      @show_duration
    end

    def ttfb_column? : Bool
      @show_ttfb
    end

    def toggle_duration_column : Nil
      @show_duration = !@show_duration
    end

    def toggle_ttfb_column : Nil
      @show_ttfb = !@show_ttfb
    end

    def set_registry(registry : Verb::Registry) : Nil
      @registry = registry
    end

    # The active view, or nil for "no view" (equivalent to the All builtin). Set by
    # HistoryController from the project's persisted `history_view` key, and again whenever the
    # operator picks one or a peer's edit lands.
    def set_view(view : SavedViews::View?) : Nil
      @view = view
    end

    # The active view as the chip and the empty state name it. Nil when nothing is narrowing —
    # All included, since a view that narrows nothing has nothing to announce.
    def active_view : SavedViews::View?
      v = @view
      v && v.narrowing? ? v : nil
    end

    # The `v:` chip of a view that shows none of the last `count` flows an import wrote, or nil.
    # The default view leaves imported flows out, so an import that worked changed nothing here.
    # Reads only the newest rows, never the whole project.
    def view_hiding_import(store : Store, count : Int32) : String?
      return nil unless (view = active_view) && count > 0 && (newest = store.max_flow_id)
      return nil unless filter = SavedViews.filter(view, scope: @scope.try(&.ql_lens))
      imported = QL.and(filter, QL.parse("src:import"))
      shown = store.search(imported, 1, since_id: newest - count - IMPORT_LOOKBACK, raise_on_error: true)
      shown.empty? ? "v:#{view.chip_label}" : nil
    rescue
      nil # a view that cannot be asked says nothing about the import
    end

    # Ids captured beside an import push its rows down; look this much further back.
    IMPORT_LOOKBACK = 1000

    # The hide-static lens (#1239): `QL.hide_static` ANDed over the scope lens, the view and the
    # bar. Set by HistoryController from the project's persisted `hide_static` key, and by the
    # Runner's toggle. A lens of the `s` shape, not a view: it composes with whichever view is on.
    def set_hide_static(hide : Bool) : Nil
      @hide_static = hide
    end

    def hide_static? : Bool
      @hide_static
    end

    def set_colormarker(cm : Colormarker) : Nil
      return if @colormarker == cm
      @colormarker = cm
      @color_memo.clear
      @color_rev = 0_u64
    end

    # --- user-defined columns (#819) -------------------------------------------------------

    # The columns this project defines, left to right. Set by HistoryController from the store
    # at boot, on tab entry, when a peer's edit lands, and after the editor commits.
    def set_columns(columns : Array(Store::DisplayColumn)) : Nil
      return if @columns.columns == columns
      @columns = Gori::DisplayColumns::Prepared.new(columns)
      # Every cached value was extracted by the OLD descriptors; keeping them would paint one
      # column's values under another's header for as long as the rows stayed on screen.
      forget_column_values
    end

    def columns : Array(Store::DisplayColumn)
      @columns.columns
    end

    # Drop every remembered value. The next draw refills what is on screen.
    def forget_column_values : Nil
      @col_values.clear
      @cache_memo.clear
      @ttfb_memo.clear
    end

    # Drop all ID-keyed colours, paths, live counts and Colormarker answers
    # when rows are deleted. Updates clear only the affected colour entries.
    #
    # A reused id cannot affect timestamps and MIME labels. Their keys
    # are the capture second and the content-type string respectively.
    private def forget_row_memos(ids : Array(Int64)) : Nil
      cm = @colormarker
      ids.each do |id|
        @color_memo.delete(id)
        @path_memo.delete(id)
        @live_counts.delete(id)
        cm.try(&.forget(id))
      end
    end

    # A peer's commit is the only signal an already-running TUI gets for a clear or delete it
    # did not perform itself. Drop the same bare-id answers as the local delete paths before
    # reloading rows; the next render repopulates only the visible window.
    def forget_all_row_memos : Nil
      @live_counts.clear # a live append moves data_version, which is what calls this
      @color_memo.clear
      @path_memo.clear
      @colormarker.try(&.forget_all)
    end

    # Where the row loop reads flow bytes from. Nil until the controller sets it, in which case
    # every user column draws blank — the same answer a descriptor that matches nothing gives,
    # and the list itself never opens a store.
    def set_column_store(store : Store) : Nil
      @col_store = store
    end

    private record VisibleColumns, timing : Bool, cache : Bool, count : Int32, heads : Store::HistoryField

    # A body descriptor in the granted prefix still needs one capped
    # detail. Consume it immediately so a screenful of bodies never piles up.
    private def load_body_columns(store : Store, id : Int64, plan : VisibleColumns) : Nil
      detail = store.get_flow(id, body_max: Gori::DisplayColumns::BODY_CAP) || return
      row = detail.row
      key = {row.id, row.created_at, row.state}
      @col_values[key] = @columns.values(detail, plan.count)
      @cache_memo[key] ||= Gori::CacheStatus.classify(detail.response_head) if plan.cache
      @ttfb_memo[{*key, row.status}] = row.ttfb_us if plan.timing
    end

    def self.open_stream?(row : Store::FlowRow) : Bool
      row.state.pending? && Sse.sse?(row.content_type)
    end

    # `● 42`: an open event stream and the events it has delivered so far, or a bare `●` when
    # none were counted (none yet, or a compressed stream). Read for on-screen rows only, once
    # per change, off the times the live appends carry (`Store#live_event_count`).
    private def live_cell(row : Store::FlowRow) : String
      count = @live_counts.fetch(row.id) do
        @live_counts.clear if @live_counts.size >= @max_rows
        @live_counts[row.id] = @col_store.try(&.live_event_count(row.id))
      end
      return "●" unless count
      count >= 10_000 ? "● #{count // 1000}k" : "● #{count}"
    end

    private def column_heads(count : Int32) : Store::HistoryField
      fields = Store::HistoryField::None
      return fields if @columns.body_scoped?(count)
      count.times do |i|
        fields |= @columns.columns[i].side.request? ? Store::HistoryField::RequestHead : Store::HistoryField::ResponseHead
      end
      fields
    end

    # Nil timings and absent headers are real answers. A wider prefix
    # needs a new extraction, but a narrower one can keep the old values.
    private def missing_fields(store : Store, row : Store::FlowRow, plan : VisibleColumns) : Store::HistoryField
      key = {row.id, row.created_at, row.state}
      fields = Store::HistoryField::None
      if plan.count > 0 && (@col_values[key]?.try(&.size) || 0) < plan.count
        if plan.heads.none?
          load_body_columns(store, row.id, plan)
          return fields
        end
        fields |= plan.heads
      end
      if plan.timing && !row.ttfb_us && row.status && !@ttfb_memo.has_key?({*key, row.status})
        fields |= Store::HistoryField::Ttfb
      end
      if plan.cache && !@cache_memo.has_key?(key)
        fields |= Store::HistoryField::ResponseHead
      end
      fields
    end

    private def remember_fields(plan : VisibleColumns, fields : Store::HistoryField, data : Store::HistoryFields) : Nil
      key = {data.id, data.created_at, data.state}
      @ttfb_memo[{*key, data.status}] = data.ttfb_us if fields.ttfb?
      @cache_memo[key] = Gori::CacheStatus.classify(data.response_head) if plan.cache && fields.response_head?
      if !plan.heads.none? && fields.includes?(plan.heads) && (@col_values[key]?.try(&.size) || 0) < plan.count
        @col_values[key] = @columns.head_values(data.request_head, data.response_head, plan.count)
      end
    end

    # The selected row's preview already fetched both whole heads and the
    # timing. Its capped bodies never feed a body-scoped column.
    private def preview_fields(row : Store::FlowRow) : Store::HistoryFields?
      return unless @preview_id == row.id && preview_enabled?
      detail = @preview_detail || return
      source = detail.row
      return unless source.created_at == row.created_at && source.state == row.state && source.status == row.status
      Store::HistoryFields.new(source.id, source.created_at, source.state, source.status,
        source.ttfb_us, detail.request_head, detail.response_head)
    end

    # Three optional fields give at most seven nonempty combinations.
    # Reuse the id arrays as the viewport advances one row at a time.
    @field_batches = {} of Store::HistoryField => Array(Int64)

    # Reserve space before collecting misses. A mid-batch clear would
    # drop hits that the current frame is about to paint.
    private def prefetch_fields(start : Int32, n : Int32, plan : VisibleColumns) : Nil
      store = @col_store || return
      @ttfb_memo.clear if plan.timing && @ttfb_memo.size + n > COL_CACHE_MAX
      @cache_memo.clear if plan.cache && @cache_memo.size + n > COL_CACHE_MAX
      @col_values.clear if plan.count > 0 && @col_values.size + n > COL_CACHE_MAX
      @field_batches.each_value(&.clear)
      n.times do |i|
        row = @rows[start + i]
        fields = missing_fields(store, row, plan)
        next if fields.none?
        if preview = preview_fields(row)
          remember_fields(plan, fields, preview)
          next
        end
        (@field_batches[fields] ||= [] of Int64) << row.id
      end
      @field_batches.each do |fields, ids|
        next if ids.empty?
        store.each_history_fields(ids, fields) { |data| remember_fields(plan, fields, data) }
      end
    end

    private def cache_status_for(row : Store::FlowRow) : Gori::CacheStatus::Signal
      @cache_memo[{row.id, row.created_at, row.state}]? || Gori::CacheStatus::Signal::None
    end

    private def ttfb_for(row : Store::FlowRow) : Int64?
      return row.ttfb_us if row.ttfb_us || row.status.nil? || @rows_rank == Store::Rank::Ttfb
      @ttfb_memo[{row.id, row.created_at, row.state, row.status}]?
    end

    # The CACHE cell's text and colour for a signal. `none` draws BLANK — most responses carry
    # no cache headers, and a column full of "NONE" is noise; the interesting signals are the
    # ones that show. `HIT` is accented (the deception candidate an operator scans for); `MISS`
    # and `DYN` are muted facts. Abbreviated to fit the 5-cell cluster slot ("dynamic" → "DYN").
    private def cache_cell(signal : Gori::CacheStatus::Signal) : {String, Color}
      case signal
      in Gori::CacheStatus::Signal::Hit     then {"HIT", Theme.accent}
      in Gori::CacheStatus::Signal::Miss    then {"MISS", Theme.muted}
      in Gori::CacheStatus::Signal::Dynamic then {"DYN", Theme.muted}
      in Gori::CacheStatus::Signal::None    then {"", Theme.muted}
      end
    end

    # Which rule paints `row`, or nil.
    #
    # Row-only rules use History's memo. Mixed rules already have a
    # bounded winner cache in the engine, filled once for the visible rows.
    # Do not turn an unresolved batch into per-row retries or permanent misses.
    private def color_for(row : Store::FlowRow, proto : Proto::Kind, cm : Colormarker?, mixed : Bool) : Store::ColorRule?
      return nil unless cm
      return cm.prefetched(row.id) { nil } if mixed
      @color_memo.fetch(row.id) do
        # Filtered lists can cycle through rows without ever calling trim_window.
        @color_memo.clear if @color_memo.size >= @max_rows
        @color_memo[row.id] = cm.match(row, proto)
      end
    end

    private def prefetch_colors(list_h : Int32) : {Colormarker?, Bool}
      cm = @colormarker
      return {nil, false} unless cm
      if cm.revision != @color_rev
        @color_rev = cm.revision
        @color_memo.clear
      end
      return {nil, false} unless cm.active?
      mixed = cm.needs_store?
      cm.prefetch(@rows, @scroll, list_h) if mixed
      {cm, mixed}
    end

    # True when the displayed list is a filtered subset (QL query, Scope lens, or a view).
    #
    # The VIEW belongs here and it is not cosmetic. `on_event` reads this to decide whether a
    # newly captured flow may be pushed straight onto @rows or has to go through `reload` — and
    # an unfiltered list may never reload at all (see the note there). Leaving a view out would
    # let the list fill, permanently, with exactly the rows the view exists to exclude, while
    # the chip claimed otherwise.
    def filtering? : Bool
      !@query.blank? || (@scope.try(&.active?) == true) || !active_view.nil? || @hide_static || !@rank.nil?
    end

    # Load flows applying the Scope lens AND the QL query. store.search returns
    # newest-first (ORDER BY id DESC); reverse when the layout pref is oldest-first.
    def reload(store : Store) : Nil
      if handler = @reload_handler
        handler.call(store)
      elsif request = prepare_search(store)
        apply_search(fetch_search(store, request))
      end
    end

    # What every refresh of the list re-reads first, the whole question or an extension of it.
    private def reload_baselines(store : Store) : Int64
      newest = store.max_flow_id || 0_i64
      # The first baseline for `prune_reused_marks`' MAX(id) comparison; later ones are its own.
      @marks_seen_max ||= newest
      # Following means everything in the store so far is seen, whether or not the query shows
      # it: a filter that matched nothing must not leave old traffic to count as `+N` once it is
      # cleared, and an empty list needs a baseline below the first flow to arrive.
      @seen_id = newest if @follow || @seen_id.nil?
      newest
    end

    record SearchRequest, filter : QL::Filter, view : SavedViews::View?, note : String?, rank : Store::Rank?,
      expected_rows : Int32 = 0
    record SearchResult, rows : Array(Store::FlowRow), note : String?, no_flows : Bool,
      view_note : String?, error : String? = nil

    alias SearchIdentity = Tuple(String, QL::Filter?, Bool, SavedViews::View?, Bool, Store::Rank?)

    def search_identity : SearchIdentity
      {@query, @scope.try(&.ql_lens.predicate), @scope.try(&.active?) == true, active_view, @hide_static, @rank}
    end

    # Compilation stays on the UI fiber. Workers receive a snapshot and never
    # consult the mutable query, scope, selection, or saved-view state.
    def prepare_search(store : Store) : SearchRequest?
      # Take one watermark before the search, including controller-scheduled reads.
      newest = reload_baselines(store)
      @suggest_store = store
      @search_error = nil
      @filter_dirty = false
      @filter_deferred = false
      @inc_prepared = nil
      @inc_updated.clear
      @inc_full = false
      # The `scope:` lens: this view already holds the Scope it applies for `s`, and a `scope:`
      # TERM is that same predicate asked as a question rather than switched on — `ql_lens` reads
      # the rules regardless of the flag (see there), so `scope:in` means the same thing with the
      # lens off. nil only before `set_scope` has run.
      lens = @scope.try(&.ql_lens)
      query_filter = QL.parse(@query, scope: lens)
      # The view's term, compiled under the SAME lens as the bar: a `scope:in` written inside a
      # view has to mean what `scope:in` means when typed, or the same words answer two
      # questions depending on where the operator put them.
      #
      # nil means the view's query compiles to EMPTY. `SavedViews.unusable_query_reason` guards
      # every write path, but a view still arrives here from a peer's settings.json or a hand
      # edit — and applying it would fold away to match-all under `QL.and`, showing EVERY flow
      # while the `v:` chip asserts a filter. Refuse it the way `reject_empty?` refuses the bar.
      view = active_view
      view_filter = SavedViews.filter(view, scope: lens)
      @view_broken = view_filter.nil?
      # The view's compiled filter is HANDED to the note, not recomputed there. Two independent
      # `SavedViews.filter` calls per reload is one QL parse too many on a path that re-runs on
      # every filter flush during capture — and, worse, two places deciding what the active view
      # compiles to, which is a drift waiting to happen the next time one of them grows a
      # condition.
      @query_note = query_note_for(query_filter, store, lens, view_filter)
      # A non-blank query that compiles to EMPTY (every term invalid — a typo'd field,
      # a bad numeric like dur:>2sec, an unterminated value) must NOT fall through to a
      # match-all search: that would show EVERY flow while the bar claims a filter is
      # active — the opposite of the ask, and dangerous on a security proxy. Reject it
      # (empty list + a note), mirroring the MCP/CLI surfaces which both reject_empty?.
      if @view_broken || QL.reject_empty?(@query, query_filter)
        @hidden_marks = nil
        @rows = [] of Store::FlowRow
        @rows_rank = @rank
        @view_note = @view_broken ? broken_view_note(view) : nil
        @no_flows = false # a refused filter says nothing about what the project holds
        @filter_dirty = false
        @selected = 0
        @scroll = 0
        self.searching = false
        return nil
      end
      combined = QL.and(QL.and(@scope.try(&.filter) || QL::EMPTY, view_filter || QL::EMPTY),
        query_filter)
      combined = QL.and(combined, QL.hide_static) if @hide_static
      # FlowRow is a large value type. Give a repeated read an allocation
      # hint without reserving a whole page for a new, possibly empty query.
      identity = search_identity
      expected = identity == @applied_search ? {@rows.size, PAGE}.min : 0
      request = SearchRequest.new(combined, view, @query_note, @rank, expected)
      @inc_prepared = {request, newest, identity}
      request
    end

    def fetch_search(store : Store, request : SearchRequest,
                     control : Store::QueryControl? = nil) : SearchResult
      rows = if rank = request.rank
               store.ranked(request.filter, rank, PAGE, control: control, expected_rows: request.expected_rows)
             else
               store.search(request.filter, PAGE, raise_on_error: true, control: control, expected_rows: request.expected_rows)
             end
      search_result(store, request, rows)
    rescue ex : Store::QueryCancelled
      raise ex
    rescue ex
      ::Log.warn { "history search failed: #{ex.message}" }
      SearchResult.new([] of Store::FlowRow, request.note, false, nil,
        "query too complex to run — narrow the filter")
    end

    private def search_result(store : Store, request : SearchRequest, rows : Array(Store::FlowRow)) : SearchResult
      empty = rows.empty? && store.flows_empty?
      note = empty_view_note(request.view, store) if rows.empty? && !empty
      SearchResult.new(rows, request.note, empty, note)
    end

    def apply_search(result : SearchResult) : Nil
      self.searching = false
      @last_filter_flush = Time.instant
      @search_error = result.error
      if result.error
        @query_note = result.error
        @inc_base = nil
        return
      end
      prev_id = selected_id
      identity = @inc_prepared.try(&.[2]) || search_identity
      return if defer_held_search?(result.rows, prev_id, identity)
      @inc_base, @inc_prepared = @inc_prepared, nil
      @inc_capped = result.rows.size >= PAGE
      @hidden_marks = nil
      @rows = result.rows
      @rows_rank = @inc_base.try(&.[0].rank) || @rank
      @rows_newest_first = Settings.history_newest_first?
      @query_note = result.note
      @rows.reverse! if @rows_rank.nil? && !newest_first?
      @no_flows = result.no_flows
      @view_note = result.view_note
      apply_search_selection(prev_id, identity)
    end

    private def apply_search_selection(prev_id : Int64?, identity : SearchIdentity) : Nil
      prev_selected = @selected
      # A NEW question (the bar or the view changed) whose answer dropped the selected flow
      # starts at the newest row: the old row INDEX means nothing in a different result. A
      # live refresh of the same question keeps clamping it, which holds the highlight still.
      previous = @applied_search
      new_question = previous && {identity[0], identity[3], identity[5]} != {previous[0], previous[3], previous[5]}
      @applied_search = identity
      kept = prev_id ? index_of(prev_id) : nil
      # A card over the list holds a following cursor on its flow too (`cursor_hold`): a
      # filtered list under capture reloads here rather than in `on_event`.
      following = @follow && !cursor_held?
      @selected =
        if following
          follow_index
        elsif kept
          kept # keep the highlight on the same flow across a reload
        elsif new_question
          follow_index
        else
          @selected.clamp(0, {@rows.size - 1, 0}.max)
        end
      # Held (following, under a card) leaves the viewport at the tail follow had it on, as
      # `on_event` does: the arrivals show above the held row instead of scrolling off.
      return if @follow
      # render's ensure_visible brings an oldest-first list's newest row in from the top.
      if new_question && kept.nil?
        @scroll = 0
        return
      end
      # The row moved by the rows that arrived above it; move the viewport by the same amount
      # so the highlight stays ON SCREEN WHERE IT WAS, as the unfiltered insert path does
      # (`on_event`: `@selected += 1; @scroll += 1`). Without this a filtered list under
      # capture crept the highlight down one row per matching flow until it hit the edge.
      @scroll = {@scroll + (@selected - prev_selected), 0}.max
    end

    # A menu resolves its target from the cursor when the action runs. If a live refresh
    # would remove that row, keep the current page until the menu closes. The next refresh
    # must run the full search because the displayed page did not absorb the batch.
    private def defer_held_search?(rows : Array(Store::FlowRow), selected : Int64?, identity : SearchIdentity) : Bool
      return false unless selected && @cursor_hold.call && @applied_search == identity
      return false if rows.any? { |row| row.id == selected }

      @inc_prepared = nil
      @inc_full = true
      @filter_dirty = true
      @filter_deferred = true
    end

    # A short note explaining a filter that matches nothing because it is INVALID (vs a
    # valid filter that genuinely has no matches) — surfaced in the empty-state hint so a
    # typo'd status:/dur:/size: or a broken body~[regex isn't misread as "no traffic".
    private def query_note_for(filter : QL::Filter, store : Store,
                               lens : QL::ScopeLens?, view_filter : QL::Filter?) : String?
      return nil if @query.blank?
      if QL.reject_empty?(@query, filter)
        return QL.reject_empty_reason(@query, scope: lens) || "invalid filter — no valid terms"
      end
      bad = QL.invalid_regex_terms(@query)
      return "invalid regex in #{bad.first}" unless bad.empty?
      # Ahead of the lens notes, which send the operator to a control that is not
      # the problem — those are about a query that RAN, this is about one that was mistyped.
      if note = mistyped_note
        return note
      end
      # A `scope:` term that runs cleanly and returns NOTHING is indistinguishable on this list
      # from "no traffic matched", and there are two states where that happens for a reason the
      # operator can act on — so name the state rather than leave an empty list to explain it.
      # The second is not a claim about this query: the `s` lens ANDs the in-scope predicate over
      # whatever is typed, so it makes `scope:in` redundant and `scope:out` (un-negated) empty,
      # and saying that costs no analysis of where the term sits in the tree.
      if QL.uses_scope?(@query)
        return "no scope rules — nothing is in scope" unless lens.try(&.configured?)
        return "the s lens also narrows to in-scope" if @scope.try(&.active?)
      end
      # Same reasoning as the `s` line above, one lens over: a view ANDs its own query over
      # whatever is typed, so a bar the operator can read in full still does not explain the
      # empty list. Named LAST because a broken regex or a dropped term is a defect in what they
      # just typed, while this one is a standing mode they may have set days ago.
      bare_word_or_lens_note
    end

    # A bare word goes ahead of the lens: the line under this note already sends the operator to
    # the view.
    private def bare_word_or_lens_note : String?
      QL.bare_word_hint(@query) || standing_lens_note
    end

    # A `field:` QL does not implement free-texts the WHOLE token, so `hostt:api` runs a
    # literal substring search, matches nothing, and is indistinguishable on this list from
    # "no such traffic". `gori run history` refuses it outright and MCP errors on it; the bar
    # must not (an operator types `meth` on the way to `method:`), so it is named once the list
    # the query produced is empty. `status>=400` is the same trap from the other side: a
    # comparison missing its colon, which free-texts and matches nothing.
    private def mistyped_note : String?
      if u = FilterAst.unknown_field(@query, FilterAst::SEPS_FIELD_REGEX, QL_KNOWN,
           QL::SIDE_PREFIXES, QL::CANDIDATE_FIELDS)
        return FilterAst.unknown_field_note(u)
      end
      QL.query_hint(@query)
    end

    private def query_recovery_hint : String
      return "esc clears the filter" if @querying
      hint = "#{key_label("history.query", "/")} to edit the filter"
      if active_view || @hide_static
        hint += " · #{key_label("history.view", "v")} to change view"
      end
      hint
    end

    # The view and the hide-static lens — the standing modes that AND over the bar. Both named
    # when both are on: either can be the one that emptied the list.
    private def standing_lens_note : String?
      if v = active_view
        note = "v:#{v.chip_label} also narrows to #{v.query}"
        return @hide_static ? "#{note} · static assets hidden" : note
      end
      @hide_static ? STATIC_HIDDEN_NOTE : nil
    end

    # Said wherever the hide-static lens might explain what the list lacks. Names `v` because
    # the toggle lives on the view picker's top row.
    STATIC_HIDDEN_NOTE = "static assets hidden — v shows them"

    # A view whose stored query compiles to nothing. `reload` refuses to APPLY it (see there),
    # so the list is empty on purpose and the operator needs to know it is the view that is
    # broken and not their filter — otherwise the only symptom is a list that will not fill.
    private def broken_view_note(view : SavedViews::View?) : String?
      return nil unless view
      "v:#{view.chip_label} is not a usable query — edit or pick another view"
    end

    # Why an active view legitimately matched nothing. The one case worth naming is provenance:
    # `src:` matches NEITHER direction on a flow captured before gori recorded it (QL::CAVEATS
    # says so), so `History` on a project older than that upgrade is empty however much traffic
    # it holds — and an empty list is exactly what "there was no proxy traffic" looks like.
    #
    # Gated on the project ACTUALLY holding such rows (`pre_provenance_flows?`, a single rowid
    # seek), not merely on it holding flows: said whenever a `src:` view came back empty it
    # would be a false explanation on every modern project, which is worse than no note — the
    # operator would go looking for an upgrade problem instead of at their view.
    private def empty_view_note(view : SavedViews::View?, store : Store) : String?
      return nil unless view
      return nil unless QL.fields_used(view.query).any? { |f| f.name == "src" }
      return nil unless store.pre_provenance_flows?
      "flows captured before gori recorded provenance match no `src:` term — try All"
    end

    # The order of the rows actually on screen. A settings change only takes
    # effect when its replacement rows arrive; binary searches and live inserts
    # must keep using the previous order while that query is pending.
    private def newest_first? : Bool
      @rows_newest_first
    end

    # Index of the live tail (newest flow) in the current display order.
    # Whether a following cursor stays on its flow as captures land: a card is up over the
    # list (`cursor_hold`), or the operator is reading the preview pane on the History tab,
    # which a capture moving the cursor would swap out from under them.
    private def cursor_held? : Bool
      @cursor_hold.call || preview_held?
    end

    private def preview_held? : Bool
      preview_enabled? && @preview_focus != :list && @tab_active.call
    end

    private def follow_index : Int32
      return 0 if @rows.empty?
      newest_first? ? 0 : @rows.size - 1
    end

    # Minimum spacing between live-capture filter reloads. A filtered / Scope-lens list
    # can't update incrementally, so every captured flow flags @filter_dirty and would
    # otherwise re-run the FULL-table search + reverse (up to PAGE rows) on each drain
    # tick — ~20×/sec under sustained capture, and a Scope lens alone puts every session
    # in this state. Coalescing to this cadence drops the frequency ~10-40× with no
    # correctness loss (@filter_dirty just accumulates until the window elapses). The
    # FIRST dirtying still reloads immediately (last-flush is nil), so the view stays live.
    FILTER_FLUSH_INTERVAL = 250.milliseconds

    # How long a search runs before the bar says so. Longer than a tick (50 ms), shorter
    # than the typing debounce plus a quick query, so a fast search never shows and a slow
    # one is labelled well before an operator wonders whether the keystroke landed.
    SEARCHING_GRACE = 150.milliseconds

    def searching=(flag : Bool) : Nil
      if flag
        @searching_since ||= Time.instant
      else
        @searching_since = nil
        @searching_shown = false
      end
      @searching = flag
    end

    # Called each tick with the loop's clock. Returns true the tick the label appears
    # (the frame is dirty); false while nothing is pending or the label is already up.
    def reveal_searching(now : Time::Instant) : Bool
      return false if @searching_shown
      since = @searching_since
      return false unless since && now - since >= SEARCHING_GRACE
      @searching_shown = true
    end

    # Apply any filtered-view staleness accumulated during a drain cycle in ONE
    # reload (vs reloading per flow event — a search+reverse of up to PAGE rows),
    # debounced to FILTER_FLUSH_INTERVAL so a busy capture can't thrash the search.
    # Returns true if it actually reloaded (so the caller can mark the frame dirty).
    def flush_filter(store : Store) : Bool
      return false unless @filter_dirty && !@searching
      return false if @filter_deferred && @cursor_hold.call
      now = Time.instant
      if (last = @last_filter_flush) && now - last < FILTER_FLUSH_INTERVAL
        return false
      end
      @last_filter_flush = now
      reload(store) unless refresh_filtered(store)
      true
    end

    # Changes the flow events did not describe — a peer's commit, a delete — so only the whole
    # question answers them.
    def stale_filter : Nil
      @filter_dirty = true
      @inc_full = true
      @host_suggest_dirty = true
    end

    # Whether the store moved in a way the flow events did not describe since this was last
    # asked. The Runner's poll sees every commit, this process's own included, and an idle
    # capture commits a heartbeat every 3 s: re-asking the whole question for those walked the
    # table each time (140 ms for `header:` at 200k flows) to draw the same rows.
    #
    # A failed search counts as unanswered, so the poll still retries it.
    def unannounced_change?(store : Store) : Bool
      seen, @flow_changes = @flow_changes, store.flow_changes
      now = @flow_changes
      return true if now.nil? || seen.nil? || @search_error
      now.peer != seen.peer || now.silent != seen.silent
    end

    # More moved flows than this in one flush and the whole question is cheaper to re-ask.
    INC_MAX_UPDATES = 500

    # …and more flows or stored bytes than this, for a filter that reads bodies: an extension runs
    # on the UI fiber, and the whole question on a worker that yields (P6).
    INC_MAX_BODIES     = 16
    INC_MAX_BODY_BYTES = 256 * 1024

    # A filtered list under capture, brought up to date WITHOUT re-running its question.
    #
    # The full search re-ran up to 4×/s while capturing, and a no-match `path:` or `header:`
    # walks the whole table each time (0.3–1 s at 500k flows). The flow events say exactly what
    # moved: flows newer than the last answer, which one `id > N` probe asks the filter about,
    # and flows whose response landed (`:updated`), which are asked again by id. The rows that
    # result are the newest PAGE matches (or the top PAGE of a ranking) — the full search's
    # answer — and go through `apply_search`, so selection, scroll, follow and the order setting
    # behave as a reload's.
    #
    # Returns false, and the caller re-asks the whole question, whenever the extension could
    # differ from it: a change no event describes (`@inc_full`), a different question or order,
    # a capped window that lost rows (the full answer would backfill from below it) or, ranked,
    # whose last place got worse, or more new matches than one page.
    private def refresh_filtered(store : Store) : Bool
      return false unless base = extendable_base
      request, through, identity = base
      newest = reload_baselines(store)
      return false unless found = extension_rows(store, request, through, newest)
      fresh, moved = found
      same = fresh.empty? && @inc_updated.empty?
      return false unless rows = same ? @rows : merged_rows(request.rank, fresh, moved)
      @inc_updated.clear
      @filter_dirty = false
      @inc_prepared = {request, newest, identity}
      if same
        @inc_base, @inc_prepared = @inc_prepared, nil
        @no_flows = false if newest > 0 # the project's first flow may be one this filter hides
        return true
      end
      apply_search(search_result(store, request, rows))
      true
    rescue ex
      ::Log.warn { "history refresh failed: #{ex.message}" }
      false
    end

    # The applied rows brought up to date: the newest PAGE, or the top PAGE of a ranking. nil when
    # a full ranked window can no longer tell. It ends at the lowest place it had, and whatever
    # ranks below that now (a row lost, or answered lower) may have to give way to a flow the
    # window never held.
    private def merged_rows(rank : Store::Rank?, fresh : Array(Store::FlowRow),
                            moved : Array(Store::FlowRow)) : Array(Store::FlowRow)?
      return prepend_fresh(fresh) if !rank && disjoint_inserts?(fresh)
      by_id = Hash(Int64, Store::FlowRow).new(initial_capacity: @rows.size + fresh.size + moved.size)
      @rows.each { |r| by_id[r.id] = r unless @inc_updated.includes?(r.id) }
      moved.each { |r| by_id[r.id] = r }
      fresh.each { |r| by_id[r.id] = r }
      rows = by_id.values
      if rank
        rows.sort! { |a, b| rank.compare(a, b) }
      else
        rows.sort! { |a, b| b.id <=> a.id }
      end
      rows.truncate(0, PAGE) if rows.size > PAGE
      return rows unless rank
      floor = @rows.last? if @inc_capped
      floor && (rows.size < PAGE || rank.compare(rows.last, floor) > 0) ? nil : rows
    end

    # since_id returns ascending ids. A read may have run past the
    # previous watermark, so only concatenate strictly disjoint ranges.
    private def disjoint_inserts?(fresh : Array(Store::FlowRow)) : Bool
      return false unless @inc_updated.empty? && !fresh.empty?
      latest = newest_first? ? @rows.first? : @rows.last?
      !latest || latest.id < fresh.first.id
    end

    # apply_search expects newest first, including in the oldest-first layout.
    private def prepend_fresh(fresh : Array(Store::FlowRow)) : Array(Store::FlowRow)
      rows = Array(Store::FlowRow).new({PAGE, @rows.size + fresh.size}.min)
      fresh.reverse_each { |r| rows << r }
      {PAGE - rows.size, @rows.size}.min.times do |i|
        rows << @rows[newest_first? ? i : @rows.size - i - 1]
      end
      rows
    end

    # The applied answer `refresh_filtered` may extend, or nil when only the whole question will do.
    private def extendable_base : {SearchRequest, Int64, SearchIdentity}?
      return nil if @inc_full || !filtering?
      return nil unless base = @inc_base
      return nil unless base[2] == search_identity && newest_first? == Settings.history_newest_first?
      return nil if @inc_updated.size > INC_MAX_UPDATES
      base
    end

    # The new matches past `through` and the moved flows that still match, or nil when the
    # extension could differ from the full answer (a page of new matches, a full window losing rows).
    private def extension_rows(store : Store, request : SearchRequest,
                               through : Int64, newest : Int64) : {Array(Store::FlowRow), Array(Store::FlowRow)}?
      ids = @inc_updated.select { |id| id <= through } # `fresh` asks about the ones past it
      return nil if request.filter.reads_bodies? && too_many_bodies?(store.flow_volume(through, ids))
      # A response-only tick has no new id range. Keep the full read for
      # a missing watermark, including the first insert into an empty project.
      fresh = if newest > 0 && newest == through
                [] of Store::FlowRow
              else
                store.search(request.filter, PAGE, since_id: through, raise_on_error: true)
              end
      return nil if fresh.size >= PAGE
      moved = [] of Store::FlowRow
      moved = store.search(QL.and(request.filter, ids_filter(ids)), ids.size, raise_on_error: true) unless ids.empty?
      return nil if @inc_capped && lost_match?(fresh, moved)
      return {fresh, moved} unless request.rank.try(&.ttfb?)
      fresh = store.with_late_columns(fresh) unless fresh.empty?
      moved = store.with_late_columns(moved) unless moved.empty?
      {fresh, moved}
    end

    private def lost_match?(fresh : Array(Store::FlowRow), moved : Array(Store::FlowRow)) : Bool
      return false if @inc_updated.empty?
      still = Set(Int64).new
      moved.each { |r| still << r.id }
      fresh.each { |r| still << r.id }
      @rows.any? { |r| @inc_updated.includes?(r.id) && !still.includes?(r.id) }
    end

    private def too_many_bodies?(volume : {Int64, Int64}) : Bool
      volume[0] > INC_MAX_BODIES || volume[1] > INC_MAX_BODY_BYTES
    end

    private def ids_filter(ids : Array(Int64)) : QL::Filter
      QL::Filter.new("id IN (#{Array.new(ids.size, "?").join(',')})", ids.map(&.as(DB::Any)))
    end

    def on_event(event : Store::FlowEvent, store : Store) : Nil
      @host_suggest_dirty = true if event.kind == :inserted
      sync_seen                                                                          # before the insert, so a row landing just after follow went off still counts
      @seen_id = {@seen_id || 0_i64, event.id}.max if @follow && event.kind == :inserted # see reload
      # The row's ANSWERS changed, so its colour has to be re-asked. An in-flight row has
      # `status` and `content_type` nil, so `status:>=500` and `proto:sse` genuinely answer
      # differently once the response lands — without this the row would keep the colour it
      # had while pending, for the rest of the session. The engine's own store-tier cache is
      # dropped for the same id and the same reason: a `body:` rule asked while the flow was
      # still in flight was asked about a response that had not arrived. Before the filter
      # return: the filtered reload brings back the same ids, so the caches would survive it.
      if event.kind == :updated
        @color_memo.delete(event.id)
        @colormarker.try(&.forget(event.id))
        @detail_updated = true if @detail.try(&.row.id) == event.id
      end
      if filtering? || @searching
        @filter_dirty = true # coalesce: the Runner reloads once after draining
        # `refresh_filtered` asks these again. Capped HERE, not at the flush: an off-tab History
        # never flushes, so past the cap the whole question is the answer and the set stops growing.
        unless event.kind == :inserted || @inc_full
          @inc_updated << event.id
          if @inc_updated.size > INC_MAX_UPDATES
            @inc_full = true
            @inc_updated.clear
          end
        end
        return
      end
      case event.kind
      when :inserted
        return if index_of(event.id)
        if row = event_row(event.id, store)
          @hidden_marks = nil if @hidden_marks && marked?(row.id)
          # Inserts arrive increasing-id (FIFO). Prepend for newest-first (id DESC),
          # append for oldest-first (id ASC) so binary search stays valid.
          if newest_first?
            # An EMPTY list has no row under the cursor: @selected/@scroll are the 0
            # placeholder, not an anchor on anything. Shifting them for the prepend below
            # would put the cursor one past the end on every insert (selected_id nil ⇒
            # ↵/r/t/d/copy all silent no-ops) — and off-tab nothing re-clamps it, so the
            # reload on_enter runs loses the id anchor too and parks the cursor on the
            # OLDEST flow of a newest-first list. Reachable after `Clear history` (or `f`
            # on an already-empty list), which leaves @follow off with @selected at 0.
            anchored = !@rows.empty?
            @rows.unshift(row)
            if @follow && cursor_held?
              # Held under a card: the highlight keeps its flow, the viewport stays at the
              # tail follow had it on, so the arrival shows above the held row.
              @selected += 1 if anchored
            elsif @follow
              @selected = 0
            elsif anchored
              # Keep the highlight + viewport on the same flows the user is looking at.
              @selected += 1
              @scroll += 1
            end
          else
            @rows << row
            @selected = @rows.size - 1 if @follow && !cursor_held?
            # Not following (or held under a card): selection/scroll stay put (new row is past the end).
          end
          trim_window if @rows.size > window_max + @trim_slack
        end
      when :updated
        if (idx = index_of(event.id)) && (row = event_row(event.id, store))
          @rows[idx] = row
        end
      end
    end

    # The row an event names. The event is already off the channel, and the poll asks again
    # only for what no event described (`unannounced_change?`), so a read that fails here has
    # to mark the list itself or the flow stays missing from it.
    private def event_row(id : Int64, store : Store) : Store::FlowRow?
      store.flow_row(id)
    rescue ex
      ::Log.warn { "history row read failed (reloading): #{ex.message}" }
      stale_filter
      nil
    end

    def move(delta : Int32) : Nil
      return if @rows.empty?
      # When the preview pane is focused, ↑/↓ scroll that side instead of the list.
      if preview_enabled? && (@preview_focus == :req || @preview_focus == :res)
        scroll_preview(delta)
        return
      end
      move_list(delta)
    end

    # The list cursor whatever has keyboard focus — the wheel over the list (`move` would
    # scroll a focused preview instead).
    def move_list(delta : Int32) : Nil
      return if @rows.empty?
      @selected = (@selected + delta).clamp(0, @rows.size - 1)
      # "Following" the live tail means sitting on the newest row (top or bottom).
      @follow = @rank.nil? && (@selected == follow_index)
      @preview_id = nil   # force refresh_preview to re-fetch on the next controller tick
      @marks.reset_anchor # a plain move re-seeds the range anchor, like a GUI list
    end

    getter selected : Int32

    # Alias getter for the selected row index (mouse dispatch readability).
    def selected_index : Int32
      @selected
    end

    # Inverts render_list's vertical layout: QL bar (rect.y), optional suggestion
    # row (only while querying), header + divider, then flow rows from list_top.
    # Returns the @rows index under (mx,my), or nil outside the list / past the
    # last populated row. Mirrors list_top/list_h and the @scroll+i row math.
    def list_row_at(rect : Rect, mx : Int32, my : Int32) : Int32?
      list_rect, _ = list_split(rect)
      return nil if list_rect.empty? || !list_rect.contains?(mx, my)
      lt = list_top(list_rect)
      list_h = {list_rect.bottom - lt, 0}.max
      i = my - lt
      return nil if i < 0 || i >= list_h
      ri = @scroll + i
      ri < @rows.size ? ri : nil
    end

    # The row a click on the list's scroll gauge asks for. The gauge rides the frame's right
    # hairline — one column OUTSIDE the list rect, which is why `list_row_at` cannot answer it
    # — and this list's `@scroll` is DERIVED from the selection by render's `ensure_visible`,
    # so the answer is a selection, not an offset. See `Frame.scroll_gauge_row`.
    def gauge_row_at(rect : Rect, mx : Int32, my : Int32) : Int32?
      list_rect, _ = list_split(rect)
      return nil if list_rect.empty?
      lt = list_top(list_rect)
      Frame.scroll_gauge_row(Rect.new(list_rect.x, lt, list_rect.w, {list_rect.bottom - lt, 0}.max),
        @rows.size, mx, my)
    end

    # Which preview sub-pane (if any) contains (mx,my). :req | :res | nil.
    def preview_pane_at(rect : Rect, mx : Int32, my : Int32) : Symbol?
      _, prev = list_split(rect)
      return nil unless prev && prev.contains?(mx, my)
      return nil if prev.h < 2
      body = Rect.new(prev.x, prev.y + 1, prev.w, prev.h - 1)
      if body.w >= 60
        mid = body.x + body.w // 2
        mx < mid ? :req : :res
      else
        half = body.y + body.h // 2
        my < half ? :req : :res
      end
    end

    # The first flow-row screen-y — mirrors render_list: hdr_y = rect.y+1 (+1 for
    # the suggestion row while querying), then +2 past the header row + divider.
    private def list_top(rect : Rect) : Int32
      hdr_y = rect.y + 1
      hdr_y += 1 if @querying
      hdr_y + 2
    end

    # Click-select a row WITHOUT opening detail: same post-conditions as `move`
    # (clamp @selected, @follow only when on the top/newest row); @scroll is left
    # to render's ensure_visible, exactly as the keyboard path relies on.
    def select_row(idx : Int32) : Nil
      return if @rows.empty?
      @selected = idx.clamp(0, @rows.size - 1)
      @follow = (@selected == follow_index)
      @preview_id = nil   # force preview refresh
      @marks.reset_anchor # same as the keyboard `move`: a plain click re-seeds the anchor
      @preview_focus = :list
    end

    # At the first (top) row — used by the Runner to pop focus up to the tab bar
    # when ↑ is pressed at the top (natural upward keyboard flow).
    def at_top? : Bool
      @selected == 0
    end

    def toggle_follow : Nil
      return if @rank
      @follow = !@follow
      @selected = follow_index if @follow && !@rows.empty?
    end

    # Select the newest flow and turn Follow on; idempotent, unlike toggle_follow.
    def back_to_live : Nil
      @rank = nil
      @follow = true
      @preview_focus = :list # a focused preview pane holds the cursor, which stops following
      @selected = follow_index if !@rows.empty?
      @marks.reset_anchor # a plain move re-seeds the range anchor, like a GUI list
    end

    # The flow id currently open in the detail overlay (nil when the list is showing).
    def detail_flow_id : Int64?
      @detail.try(&.row.id)
    end

    # The row the drill-in actually has OPEN, as an index into the filtered list — not the
    # cursor. Live capture advances the cursor (`@selected = 0` under follow, which is the
    # default) while the detail stays on its own flow, and `history_target_flow_id` already
    # carries that warning for every detail verb: a rail keyed off `@selected` would band a
    # row that is not open, print someone else's position, and step from the tail.
    #
    # nil when the open flow is not in the list at all — a deep link from Issues, Sitemap,
    # Discover or a link jump can open a flow the current filter excludes — and then there is
    # no rail, no position and nothing to step through.
    # `row_index`, not an `@rows.index { }` scan: this is on the per-frame path (the rail,
    # the crumb, the step hint) and @rows runs to MAX_ROWS, while `index_of` behind it is an
    # O(log n) binary search over the same id-ordered list every other lookup here uses.
    def detail_row_index : Int32?
      id = detail_flow_id || return nil
      row_index(id)
    end

    # Rows in the filtered list — the bound the item step clamps against.
    def row_count : Int32
      @rows.size
    end

    # The applied filter filled its page, so the loaded rows may not be every match.
    def capped? : Bool
      @inc_capped
    end

    # The rail's window of list context around the open flow — see DrillIn. Maps the list row
    # onto the shared three-part shape; nothing of the list RENDERER is involved, which is
    # what keeps a 200-line column layout out of a three-row readout.
    def rail_rows : Array(DrillIn::RailRow)
      n = rail_count
      return [] of DrillIn::RailRow if n == 0
      start = rail_start
      now = relative_now
      Array.new(n) do |i|
        r = @rows[start + i]
        status, scolor = status_cell(r)
        DrillIn::RailRow.new(status, "#{r.method} #{host_cell(r)}#{origin_path_memo(r)}",
          fmt_time_memo(r.created_at, now: now), scolor)
      end
    end

    # The drill-in as a whole: the list rail (when it fits) over the flow detail. ONE entry
    # point, so the controller cannot draw the rail and then hit-test as though it were not
    # there.
    def render_drill(screen : Screen, inner : Rect, focused : Bool, strip_focused : Bool) : Nil
      body, meta = render_rail_chrome(screen, inner, focused, active: focused || strip_focused)
      render_detail(screen, body, focused: focused, strip_focused: strip_focused, step_meta: meta)
    end

    # The drill-in's breadcrumb. ONE derivation, read by `render_detail` AND by
    # HistoryController's click hit-test — the `‹` is a control, and a control drawn from
    # one rect and hit-tested against another is a dead button (which is what the old
    # ` ‹ list ` was in all three tabs).
    #
    # `pos` counts the FILTERED list and names the OPEN flow's place in it, which is what
    # the step chords move through.
    def detail_crumb : Frame::Crumb?
      d = @detail || return nil
      row = d.row
      pos = detail_row_index.try { |i| "#{i + 1}/#{@rows.size}" }
      subject = crumb_subject("#{row.method} #{host_cell(row)}#{origin_path_memo(row)}")
      # The name beside the `‹` is where it goes. The place in the list is still History's,
      # which is what ⇧N/⇧P step through, so a guest detail says whose count it is.
      return Frame::Crumb.new("HISTORY", subject, pos) unless from = @detail_from
      Frame::Crumb.new(from.upcase, subject, pos.try { |p| "HISTORY #{p}" })
    end

    # The tab an open detail was opened from, nil for one opened on History itself. While it
    # is set the detail is a guest: the list cursor and follow are left alone, so the tab is
    # as the operator left it.
    getter detail_from : String? = nil

    def selected_id : Int64?
      @rows[@selected]?.try(&.id)
    end

    # The id at a list index, and the index an id currently sits at — the pair a caller uses
    # to carry a row across a reload that may reorder or drop it (a click that also applies
    # the QL query). nil when the index is off the window / the id is no longer in it.
    def row_id_at(idx : Int32) : Int64?
      @rows[idx]?.try(&.id)
    end

    def row_index(id : Int64) : Int32?
      index_of(id)
    end

    def empty? : Bool
      @rows.empty?
    end

    # The project holds no flow at all, whatever the bar says. What the space menu reads:
    # nothing to mark or wipe, one thing to do.
    def project_empty? : Bool
      @rows.empty? && @no_flows
    end

    # ...and nobody typed a query, so the list is the first-run card. What the footer reads:
    # it names the card's action only while the card is what is on screen.
    def awaiting_first_flow? : Bool
      project_empty? && @query.blank? && !@searching_shown && !@search_error
    end

    # Selected list row (nil when empty) — used to name the flow in the delete confirm.
    def selected_row : Store::FlowRow?
      @rows[@selected]?
    end

    # --- marks (multi-select, #442) -------------------------------------------

    def marked?(id : Int64) : Bool
      @marks.marked?(id)
    end

    def mark_count : Int32
      @marks.size
    end

    # Only membership matters. Cursor motion, scrolling and updates to
    # existing rows leave the count valid on every subsequent frame.
    @hidden_marks : Int32?

    # Marks whose flow is NOT in the current window (filtered out, trimmed, or deleted).
    # Surfaced next to the count so a set larger than what's on screen is never a surprise.
    def marked_hidden_count : Int32
      return 0 if @marks.empty?
      @hidden_marks ||= count_hidden_marks
    end

    private def count_hidden_marks : Int32
      # A few marks cost a few binary searches in either chronological
      # order. Rankings have no id ordering, so always walk those once.
      if !@rows_rank && @marks.size <= @rows.size // 16
        @marks.count { |id| index_of(id).nil? }
      else
        @marks.hidden_count(@rows, &.id)
      end
    end

    # Marks in DISPLAY order. Flow ids are monotonic with capture time and the list is
    # ordered by id, so sorting by id reproduces display order exactly — including for
    # marks that are currently off-window, which no @rows walk could place.
    def marked_ids : Array(Int64)
      ids = @marks.to_a.sort!
      ids.reverse! if newest_first?
      return ids unless @rows_rank
      visible = @rows.compact_map { |row| row.id if @marks.marked?(row.id) }
      visible + (ids - visible)
    end

    # The effective target set every batch verb acts on: the marks if any are set, else
    # the cursor row (#442). One rule, so a verb needs no notion of "batch mode".
    def target_ids : Array(Int64)
      return marked_ids unless @marks.empty?
      [selected_id].compact
    end

    # The ONE flow a batch verb should treat as privileged when it genuinely needs a single
    # representative — the issue form's title/host, Discover's header donor. NOT `target_ids.first`:
    # that follows the display order, so a pure layout preference (history_list_order) would flip
    # which flow gets to name the issue or donate its cookies. The cursor row wins when it is
    # itself a target (it is the flow you were looking at); otherwise the oldest, which is stable
    # under every sort and filter.
    def primary_target_id : Int64?
      ids = target_ids
      return nil if ids.empty?
      cur = selected_id
      return cur if cur && ids.includes?(cur)
      ids.min
    end

    # `t` — flip the cursor row's mark, then step to the next OLDER flow, so a run of `t` marks
    # consecutive rows. "Older", not "down": follow parks the cursor on the newest row, which is
    # the BOTTOM row under oldest-first order — stepping down there is a clamp, so the second `t`
    # would land on the same row and un-mark what the first just marked. Walking away from the
    # live tail is the triage gesture ("this one and the next few older ones") and works in both
    # orders. The anchor lands on the row just toggled, so `t` then ⇧↓ extends from it.
    def toggle_mark : Nil
      return unless id = selected_id
      @hidden_marks = nil
      @marks.toggle(id)
      if @marks.marked?(id)
        selected_row.try { |r| @mark_stamps[id] = r.created_at }
      else
        @mark_stamps.delete(id)
      end
      step_cursor(@rows_rank ? 1 : (newest_first? ? 1 : -1))
    end

    # ⇧T — mark every LOADED row in the current filtered list, unioned with what's already
    # marked (so narrowing the filter twice accumulates rather than replaces).
    def mark_all : Nil
      ids = @rows.each.map do |row|
        @mark_stamps[row.id] = row.created_at
        row.id
      end
      @marks.mark_all(ids, selected_id)
      @hidden_marks = @marks.size - @rows.size
    end

    def clear_marks : Nil
      @hidden_marks = nil
      @marks.clear
      @mark_stamps.clear
    end

    # Drop every mark whose flow is gone or is now a DIFFERENT flow under the same id — the
    # peer-change check (`HistoryController#on_external_change`, and `on_enter` with
    # `full: true`). An id could be reused only after `MAX(id)` fell below it (before V39), so a
    # tick reads that one index end and pays for the batched read of every marked row only when
    # it dropped; the capture's own commits move `data_version` every poll and never lower it.
    # Tab entry checks in full: the drop may have happened, and been climbed back past, while
    # History was not the tab being told.
    def prune_reused_marks(store : Store, *, full : Bool = false) : Nil
      top = store.max_flow_id || 0_i64
      last = @marks_seen_max
      @marks_seen_max = top
      return if @marks.empty?
      return unless full || (last && top < last)
      now = {} of Int64 => Int64
      @marks.to_a.each_slice(500) { |ids| store.flow_rows(ids).each { |r| now[r.id] = r.created_at } }
      gone = @marks.select { |id| (at = now[id]?).nil? || ((was = @mark_stamps[id]?) && was != at) }
      unmark_ids(gone) unless gone.empty?
    end

    # End a ⇧arrow range gesture AND hand back everything it marked — what letting go of ⇧
    # and pressing a plain arrow does in a GUI list, where the highlight collapses instead of
    # being left behind. Only the gesture's own ids go: `t`/⇧T marks are
    # deliberate tags, and there is no ctrl+arrow here to step the cursor past them without
    # disturbing them, so dropping those too would put a discontiguous set out of reach
    # ("mark this one, skip three, mark that one"). Returns how many marks it gave back, so
    # the caller can say so rather than let a range vanish silently.
    def end_mark_gesture : Int32
      removed = @marks.end_gesture { |id| @mark_stamps.delete(id) }
      @hidden_marks = nil if removed > 0
      removed
    end

    # Drop specific marks — the post-batch-delete prune, so a deleted flow's id can't
    # linger in the set and inflate the next count.
    def unmark_ids(ids : Enumerable(Int64)) : Nil
      @hidden_marks = nil
      ids.each { |id| @marks.delete(id); @mark_stamps.delete(id) }
      @marks.reset_anchor if (a = @marks.anchor) && !@marks.marked?(a) && index_of(a).nil?
    end

    # ⇧↑/⇧↓ — extend a contiguous range from the anchor, the keyboard form of a GUI
    # shift+click. The anchor is seeded from the cursor when it's unset or off-window
    # (a plain move/click clears it), so the first ⇧arrow always starts from where you are.
    def extend_marks(delta : Int32) : Nil
      return if @rows.empty?
      anchor_idx = @marks.anchor.try { |a| index_of(a) }
      from = @selected
      step_cursor(delta)
      @hidden_marks = nil
      dropped = @marks.extend_range(anchor_idx, from, @selected) { |i| @rows[i]?.try(&.id) }
      # The range's rows are all marked now; stamp the ones that were not, and unstamp what it
      # gave back.
      lo, hi = {anchor_idx || from, @selected}.minmax
      (lo..hi).each { |i| @rows[i]?.try { |r| @mark_stamps[r.id] ||= r.created_at } }
      dropped.each { |id| @mark_stamps.delete(id) }
    end

    # Cursor step used by the mark gestures. Deliberately NOT `move` (which redirects to
    # scroll_preview when a preview pane is focused) and NOT the controller's
    # move_selection (which pops focus to the tab bar at the top row — that would eject
    # you mid-range-selection). Clamps, so it saturates at both ends instead of wrapping.
    private def step_cursor(delta : Int32) : Nil
      return if @rows.empty?
      @selected = (@selected + delta).clamp(0, @rows.size - 1)
      @follow = (@selected == follow_index)
      @preview_id = nil # force refresh_preview on the next controller tick
    end

    # Short "METHOD /path" label for confirm dialogs; falls back to "flow #id".
    def flow_summary(id : Int64) : String
      if (d = @detail) && d.row.id == id
        return "#{d.row.method} #{Url.origin_path(d.row.target)}"
      end
      if row = @rows.find { |r| r.id == id }
        return "#{row.method} #{Url.origin_path(row.target)}"
      end
      "flow ##{id}"
    end

    # Hard-delete one flow by id, then re-anchor the list. Closes the detail if it was
    # showing that flow. Id is captured by the controller at confirm-open time so a
    # live-capture reload can't retarget the delete.
    def delete_by_id(store : Store, id : Int64) : Bool
      delete_ids(store, [id])
    end

    # Batch form (#442): one store round-trip for N marked flows, then the same
    # re-anchoring. The deleted ids are pruned from the mark set so a stale mark can't
    # inflate the next count.
    #
    # Returns whether the write committed. On a rollback NOTHING local is touched — the marks
    # in particular stay put, because they are the only remaining handle on the set the user
    # asked to delete, and dropping them on a failed write would leave no way to retry.
    def delete_ids(store : Store, ids : Array(Int64)) : Bool
      return true if ids.empty?
      return false unless store.delete_flows(ids)
      close_detail if @detail.try(&.row.id).try { |d| ids.includes?(d) }
      clear_preview if @preview_id.try { |p| ids.includes?(p) }
      unmark_ids(ids)
      # `flows.id` was a REUSABLE rowid before V39, so a delete was the one event after which a
      # memo keyed by id could be asked about a DIFFERENT flow. The `{id, created_at, state}` key already makes
      # that collision require a shared capture microsecond; dropping the memo here removes it
      # outright for every deletion gori itself performs.
      forget_column_values
      # The colour memo, the PATH memo and the engine's store-tier cache are keyed by the BARE
      # id, so they had no such near-miss to rely on: delete the only flow, capture one more,
      # and SQLite hands the new flow the same rowid — which then read the deleted flow's
      # answer and was painted by a rule it does not match, under the deleted flow's path.
      # All three are dropped for exactly the ids that went.
      forget_row_memos(ids)
      remove_deleted_rows(ids)
      reload(store)
      true
    end

    # A replacement query is asynchronous in the TUI. Committed deletions must
    # disappear immediately, especially since the Store can reuse their rowids.
    private def remove_deleted_rows(ids : Array(Int64)) : Nil
      anchor = selected_id
      previous = @selected
      deleted = ids.to_set
      @hidden_marks = nil
      @rows.reject! { |row| deleted.includes?(row.id) }
      @selected = (anchor.try { |id| index_of(id) } || @selected).clamp(0, {@rows.size - 1, 0}.max)
      @scroll = (@scroll + @selected - previous).clamp(0, {@rows.size - 1, 0}.max)
    end

    # Wipe every History flow, close detail/preview, and reload the list.
    #
    # Returns whether the wipe COMMITTED. `delete_ids` one method up already answers this and
    # its caller branches on it; `clear` was the one History write that dropped it — and the
    # `reload` below made the contradiction visible, repopulating the list with the flows that
    # are still there while the status line said they were gone.
    #
    # On a rollback NOTHING local is touched, the same contract as `delete_ids`: the marks and
    # the open detail stay, since every flow they point at is still there.
    def clear(store : Store) : Bool
      return false unless store.clear_flows
      close_detail
      clear_preview
      clear_marks
      forget_column_values # see delete_ids
      # And the id-keyed memos: every flow they answered for is gone. (Before V39 a clear also
      # restarted rowid numbering, so the next capture reused the id they most likely held.)
      forget_all_row_memos
      @rows.clear
      @selected = 0
      @scroll = 0
      reload(store)
      true
    end

    # --- QL bar editing ------------------------------------------------------

    # Replace the bar's contents wholesale, caret at the end. Two callers: `^E` in the view picker
    # (runner/views.cr), which loads a saved view's query back into the bar to be edited — the ONLY
    # place a view writes to @query, since picking one is a lens and deliberately leaves what the
    # operator typed alone — and the Sitemap's "Show in History".
    def set_query(text : String) : Nil
      @query = text
      @qcx = @query.size
      @preedit = ""
      popup_close
      @filter_dirty = true
      @filter_deferred = false
    end

    # --- the opt-in completion dropdown (`↓`) ---------------------------------
    # The inline row stays the default; this is the roomier second view of the same candidates.
    # See `SuggestPopup` for why it is opt-in rather than the primary shape.

    def popup_open? : Bool
      @popup.open?
    end

    # `↓`: open the dropdown, or move down inside it. Nil rather than Bool — the key is claimed
    # either way, and an earlier Bool "so the key falls through" was a contract no controller
    # honoured, which is worse than not offering one.
    def popup_down : Nil
      return @popup.move(1) if @popup.open?
      @popup_requested = true
      sync_popup
    end

    def popup_up : Nil
      @popup.move(-1)
    end

    def popup_close : Nil
      @popup_requested = false
      @popup.close
    end

    # Keep the candidate set in step with the query on every edit. The popup re-anchors its
    # selection onto the same candidate when it survived, and shuts itself when the edit left
    # nothing to show — an empty dropdown is a hole in the list for no content.
    private def sync_popup : Nil
      return unless @popup.open? || @popup_requested
      suggestions = query_suggestions
      @popup.set(suggestions)
      # An empty asynchronous result is still loading, not "no candidates".
      # Remember the opt-in gesture until it arrives, but never reopen after Esc.
      @popup_requested = suggestions.empty? && @suggestions_pending
      @popup.open!
    end

    # IME composing text, drawn (underlined) at the caret without touching the
    # committed query — same model as TextArea. Cleared when a char commits.
    def set_preedit(text : String) : Nil
      @preedit = text
    end

    # Suggestions for the token under the cursor: field names, then field values.
    # FilterAst::Cursor carries the grammar's punctuation through, so `-ho` → `-host:`
    # and `(ho` → `(host:` — the same peeling every other filter bar uses.
    def query_suggestions : Array(String)
      @suggestions_pending = false
      cur = FilterAst.token_at(@query, @qcx)
      return [] of String if cur.core.empty?
      fields =
        if colon = cur.core.index(':')
          field = cur.core[0...colon].downcase
          prefix = FilterAst.unquote_prefix(cur.core[(colon + 1)..])
          suggest_values(field, prefix).map { |s| "#{cur.prefix}#{s}" }
        else
          prefix = cur.core.downcase
          QL_FIELDS.compact_map { |field| "#{cur.prefix}#{field}:" if field.starts_with?(prefix) }
        end
      # ...then the boolean operators, which no field pool can offer. The whole CURSOR, so an
      # operator candidate carries the token's `(` the way a field one does. See
      # `QuerySuggest::OPERATORS`.
      QuerySuggest.with_operators(fields, cur)
    end

    # --- detail view ---------------------------------------------------------

    # settings:display — which detail pane opens first: request (default) or response.
    #
    # `response` means the RESPONSE pane on a socket too, and that is a deliberate change: it
    # used to land on the transcript, because the transcript was what the :response slot drew.
    # Special-casing a socket back to MESSAGES would rebuild the very ambiguity splitting the
    # panes removed — "response" would again mean two different things depending on the flow —
    # so a socket opens on the handshake the server sent and MESSAGES is one → away.
    private def initial_detail_pane : Symbol
      Settings.default_detail_pane == "response" ? :response : :request
    end

    def open_detail(store : Store) : Bool
      id = selected_id
      return false unless id
      open_detail_id(id, store)
    end

    # Open a specific flow's detail by id, regardless of the current list selection
    # (used by the Issues tab to jump back to an issue's linked evidence). Also
    # syncs @selected to it when the row is in the current list, so back/▲▼ behave —
    # unless it is a guest from another tab (`detail_from`).
    def open_detail_id(id : Int64, store : Store, from : String? = nil) : Bool
      return false unless detail = store.get_flow(id)
      @detail = detail
      @detail_from = from
      @detail_read_at = Time.instant
      @detail_stale = false
      @detail_updated = false
      @ws_narrow = nil # a narrow belongs to the flow it was made on, and so does its query
      @last_search = ""
      info = store.history_detail_info(id)
      @detail_frozen = info.frozen
      # A deep-linked OLDER flow must survive a live reload — otherwise follow mode snaps
      # @selected back to the tail on the next data_version tick, losing the anchor.
      select_flow(id) unless from
      # WebSocket flows (101) carry a captured message log; h2 flows link to their
      # connection's raw frame log. Both are loaded as a bounded most-recent window
      # (DETAIL_LOG_CAP) with the full count kept for the "older not loaded" note.
      load_detail_logs(store, info: info)
      @detail_scroll = 0
      detail_wrap_reset
      @split_marks.clear
      @split_left = :request
      @split_right = :response
      @detail_pane = initial_detail_pane
      @detail_focus = :strip # open lands on the strip (sub-tabs/chips); down-arrow enters the body
      drop_detail_cache
      @detail_hex = false # hex is a deliberate per-open peek — don't carry it into the next flow
      drop_detail_bytes
      @detail_read.reset
      true
    end

    # The list cursor on the row `id` sits at, or the nearest one when the list has no such row.
    private def select_flow(id : Int64) : Nil
      if idx = index_of(id)
        @selected = idx
        @follow = false if idx != follow_index
      else
        @follow = false
        if nearest = nearest_row_index(id)
          @selected = nearest
        end
      end
    end

    def close_detail : Nil
      @detail.try { |detail| select_flow(detail.row.id) } unless @detail_from
      @detail = nil
      @detail_from = nil
      drop_detail_cache
      @detail_frames = nil # release the h2-frame / ws-message payload arrays (can be MiB)
      @detail_ws = nil
      @ws_message_lines = nil
      @detail_frames_total = 0
      @detail_ws_total = 0
      @ws_narrow = nil
      @last_search = ""
      @detail_original = nil
      @detail_original_resp = nil
      @detail_rewrite_note = nil
      @detail_interims = nil
      @detail_sse = false
      @detail_saml = nil
      @detail_jwts = [] of Jwt::Found
      @detail_graphql = nil
      @detail_graphql_ws = [] of GraphqlWs::Frame
      @graphql_ws_transcript.clear
      @detail_ws_proto = [] of WsProto::Frame
      @ws_subprotocols = [] of String
      @ws_proto_label = nil
      @ws_decode_key = {-1, -1_i64}
      @detail_form = nil
      @detail_rpc = nil
      @detail_llm = nil
      @detail_rpc_summary = nil
      @decoded_id = nil
      drop_detail_bytes
      @detail_read.reset
    end

    # Load @detail's WS/h2 logs as a bounded most-recent window + record full counts.
    # Reads @detail (both callers set it first); a frame/message-less flow → nil.
    private def load_detail_logs(store : Store, *, refresh_ws : Bool = false, info : Store::HistoryDetailInfo? = nil) : Nil
      detail = @detail
      if info && !info.messages
        replace_detail_ws(nil)
        @detail_ws_total = @ws_narrow_of = 0
      elsif detail
        load_detail_ws(store, detail.row.id, refresh_ws)
      end
      if detail
        load_detail_frames(store, detail, refresh: refresh_ws)
      else
        @detail_frames = nil
        @detail_frames_total = 0
      end
      # Primary-key reads, and only for a row the list already flags as edited or rewritten.
      @detail_original = detail.try { |d| Gori::Interceptor.original(store, d, Store::RuleTarget::Request) }
      @detail_original_resp = detail.try { |d| Gori::Interceptor.original(store, d, Store::RuleTarget::Response) }
      @detail_rewrite_note = detail.try { |d| d.row.rewritten_by.try { |refs| rewrite_note(store, d.row.id, refs) } }
      @detail_interims = if detail && (!info || info.interims)
                           store.interims(detail.row.id)
                         end
      # SSE events are a derived view (parsed from the stored response body at
      # render time — no table), so here we only flag whether to offer the pane.
      @detail_sse = !!(detail && sse_response?(detail))
      decode_protocols(detail)
    end

    # The connection's newest frames and their full count. A refresh reads only the frames
    # logged since; whether anything moved is the answer.
    private def load_detail_frames(store : Store, detail : Store::FlowDetail, *, refresh : Bool = true) : Bool
      unless cid = detail.h2_conn_id
        @detail_frames = nil
        @detail_frames_total = 0
        return false
      end
      held = @detail_frames if refresh
      window = store.h2_frame_window(cid, DETAIL_LOG_CAP, held: held, held_total: @detail_frames_total)
      return false unless window
      @detail_frames, @detail_frames_total = window
      true
    end

    private def load_detail_ws(store : Store, flow_id : Int64, refresh : Bool) : Nil
      # The captured transcript is what offers the pane. An HTTP/2 extended CONNECT
      # can have WebSocket messages with status 200 (#733, #742).
      previous = @detail_ws if refresh
      cursor = previous.try(&.last?).try { |last| {last.id, @detail_ws_total} }
      match = @ws_narrow.try { |q| QL.ws_message_cond(q, regex: false) }
      window = store.ws_history_window(flow_id, DETAIL_LOG_CAP, match, cursor: cursor)
      if window.append && previous
        append_detail_ws(previous, window.messages) unless window.messages.empty?
      else
        replace_detail_ws(window.total > 0 ? window.messages : nil)
      end
      @detail_ws_total = window.matches
      @ws_narrow_of = window.total
    end

    private def replace_detail_ws(messages : Array(Store::WsMessage)?) : Nil
      @detail_ws = messages
      @ws_message_lines = nil
      @graphql_ws_transcript.clear
    end

    private def append_detail_ws(previous : Array(Store::WsMessage), added : Array(Store::WsMessage)) : Nil
      overflow = Math.max(previous.size + added.size - DETAIL_LOG_CAP, 0)
      overflow.times { |index| @graphql_ws_transcript.discard(previous[index].id) }
      @detail_ws = previous[overflow..].concat(added)
      if (lines = @ws_message_lines) && @ws_message_theme == Theme.revision
        lines.shift(overflow) if overflow > 0
        added.each { |message| lines << ws_message_line(message) }
      else
        @ws_message_lines = nil
      end
    end

    # The response is a Server-Sent Events stream (drives the EVENTS pane). Scans
    # the response head's content-type, which may carry a charset param.
    private def sse_response?(detail : Store::FlowDetail) : Bool
      Sse.event_stream?(detail.response_head)
    end

    # Parse the optional decoded-protocol panes (SAML / JWT / GraphQL / PARAMS) ONCE
    # per opened flow — derived from the stored bytes, no table. Each result is cached
    # in an ivar; a nil/empty one means that pane isn't offered (see detail_panes).
    private def decode_protocols(detail : Store::FlowDetail?) : Nil
      unless detail
        @detail_saml, @detail_jwts, @detail_graphql, @detail_form = nil, [] of Jwt::Found, nil, nil
        @detail_rpc, @detail_llm = nil, nil
        @detail_rpc_summary = nil
        @detail_graphql_ws = [] of GraphqlWs::Frame
        @detail_ws_proto = [] of WsProto::Frame
        @ws_subprotocols = [] of String
        @ws_proto_label = nil
        @ws_decode_key = {-1, -1_i64}
        @decoded_id = nil
        return
      end
      # The HANDSHAKE panes (SAML / JWT / GraphQL body / PARAMS) read the request/response
      # bytes, which are immutable once captured — INCLUDING a 101 flow, whose handshake never
      # grows even though its message transcript does. So they re-decode only when the FLOW
      # changes or its own bytes are still arriving (a pending non-101 flow). Re-scanning a
      # multi-MiB body on every refresh poke bought nothing; the 101 exclusion that used to sit
      # here forced exactly that, because it made the whole method re-run for a WebSocket.
      if @decoded_id != detail.row.id || (!detail.row.state.complete? && detail.row.status != 101)
        tgt = detail.row.target
        rh, rb = detail.request_head, detail.request_body
        sh, sb = detail.response_head, detail.response_body
        @detail_saml = Saml.from_flow(tgt, rh, rb, sh, sb)
        @detail_jwts = Jwt.from_flow(tgt, rh, rb, sh, sb)
        @detail_graphql = Graphql.from_flow(tgt, rh, rb)
        @detail_form = FormData.from_flow(tgt, rh, rb)
        @detail_rpc = JsonRpc.from_flow(rh, rb, sh, sb)
        @detail_llm = LlmCall.from_flow(rh, rb, sh, sb)
        @detail_rpc_summary = rpc_summary(detail)
        # The negotiated subprotocol is a HINT for the transcript decoders and lives in the
        # handshake, which never grows — so it is read here with the other head-derived panes
        # rather than on every transcript rebuild.
        @ws_subprotocols = WsProto.subprotocols(rh, sh)
        @decoded_id = detail.row.state.complete? ? detail.row.id : nil
        @ws_decode_key = {-1, -1_i64} # the flow changed → force the transcript panes to rebuild
        @ws_proto_label = nil
      end
      # The transcript-derived panes track the MESSAGES window. When it moves, the GraphQL
      # projection reuses its scans for retained messages and updates their frame numbers.
      ws = @detail_ws || [] of Store::WsMessage
      key = {ws.size, ws.last?.try(&.id) || -1_i64}
      # Not while the MESSAGES pane is narrowed: these panes decode the socket, not the matches,
      # so they keep the full window they were built from (a narrow always starts from one).
      if @ws_decode_key != key && @ws_narrow.nil?
        @detail_graphql_ws = @graphql_ws_transcript.decode(ws)
        @detail_ws_proto = WsProto.from_messages(ws, @ws_subprotocols)
        @ws_decode_key = key
        # The chip label is decided ONCE per opened flow, on the first rebuild that decodes
        # anything, and then held. `WsProto.primary` moves as a socket talks — a SockJS session
        # whose first strong frame is the wrapper reads `SOCKJS` until a carried STOMP frame
        # arrives — and a chip that CHANGES WIDTH mid-session shifts every chip to its right,
        # which is the same hazard the MESSAGES label refuses a live `(N)` count for (below).
        # The pane's own summary line is the live answer and does name a later protocol.
        @ws_proto_label ||= WsProto.primary(@detail_ws_proto).try { |p| WsProto.label(p).upcase }
      end
    end

    # A call's application outcome can live in a gRPC-Web body trailer or a Connect
    # end-stream message, while the HTTP status stays 200. Parse it when the opened
    # detail changes, not during each screen draw. Unknown outcomes stay unknown.
    private def rpc_summary(detail : Store::FlowDetail) : {String, Bool}?
      request_type = MediaType.of(detail.request_head)
      response_type = MediaType.of(detail.response_head)
      if Proxy::H2::Grpc.web?(request_type) || Proxy::H2::Grpc.web?(response_type)
        return grpc_web_summary(detail, request_type, response_type)
      end
      return nil unless Proxy::H2::Connect.call?(detail.request_head)
      connect_summary(detail, request_type)
    end

    private def grpc_web_summary(detail : Store::FlowDetail, request_type : String?,
                                 response_type : String?) : {String, Bool}
      type = Proxy::H2::Grpc.web?(response_type) ? response_type : request_type
      label = Proxy::H2::Grpc.web_text?(type) ? "gRPC-Web text" : "gRPC-Web"
      status, _ = Proxy::H2::Grpc.wire_trailer_status(detail.response_head, detail.response_body)
      status ? {"#{label} · #{status} #{Proxy::H2::Grpc.status_name(status)}", status != 0} : {"#{label} · outcome unknown", false}
    end

    private def connect_summary(detail : Store::FlowDetail, request_type : String?) : {String, Bool}
      streaming = Proxy::H2::Connect.streaming?(request_type)
      label = streaming ? "Connect stream" : "Connect unary"
      if outcome = Proxy::H2::Connect.outcome(detail.request_head, detail.row.status,
           detail.response_head, detail.response_body)
        code = outcome.code
        shown = code.bytesize <= 64 && code.matches?(/\A[a-z][a-z0-9_]*\z/) ? code : Screen.fit(code.inspect, 80)
        return {"#{label} · #{shown}", true}
      end
      if streaming
        ended = Proxy::H2::Connect.end_stream?(detail.response_head, detail.response_body)
        return {"#{label} · #{ended ? "OK" : "outcome unknown"}", false}
      end
      {"#{label} · #{detail.row.status == 200 ? "OK" : "outcome unknown"}", false}
    end

    # The synthetic log panes (MESSAGES / FRAMES / EVENTS) and the decoded-protocol panes
    # render as text and have no raw-byte hex view, unlike REQUEST/RESPONSE. The WebSocket
    # MESSAGES pane belongs here because its bytes live in the ws_messages table, NOT in
    # response_body — otherwise x/w would fall back to hex/reveal of bytes this pane is not
    # showing.
    private def log_pane? : Bool
      case @detail_pane
      when :messages, :frames, :events, :saml, :jwt, :graphql, :ws_proto, :rpc, :llm, :params then true
      else                                                                                         false
      end
    end

    # 'x' toggles a raw hex dump of the current pane (request/response bytes).
    def toggle_detail_hex : Nil
      return if log_pane? # frames/events have no raw-bytes hex; don't strand a hidden flag
      @detail_hex = !@detail_hex
      @detail_revision += 1
      @detail_scroll = 0 # row-based offset differs from the line-based one
      @split_marks.clear
      detail_wrap_reset
      @detail_read.reset
    end

    # Re-fetch the currently-open detail from the store (e.g. a peer instance filled
    # in the response, or appended ws/h2 frames) WITHOUT resetting the pane/scroll.
    # No-op when no detail is open. Returns true if it refreshed.
    def refresh_detail(store : Store, now : Time::Instant = Time.instant) : Bool
      return false unless detail = @detail
      # A Complete, non-streaming flow's captured bytes are immutable (written once),
      # so a data_version poke from OTHER flows committing has nothing to pick up here.
      # Skipping avoids re-running the windowed/pretty body build on a stable open flow
      # every poll during a live capture. Pending flows (response still arriving) and
      # streaming flows — WebSocket (101) and HTTP/2, whose message/frame logs keep
      # growing — still refresh.
      return false if detail.row.state.complete? && detail.row.status != 101 && detail.h2_conn_id.nil?
      # A settled HTTP/2 exchange is just as immutable: only its connection's frame log grows,
      # with every other stream on it. Re-reading the flow for that decoded a compressed
      # multi-MB body again on each poke of a busy capture.
      return refresh_detail_frames(store, detail) if only_frames_grow?(detail)
      # An open event stream is re-read whole and re-parsed on every refresh, so it waits the
      # Repeater's size-stretched pause between them (P6); `live_detail_tick` catches up the one
      # a quiet stream would otherwise leave unshown.
      if HistoryView.open_stream?(detail.row) && now - @detail_read_at < RepeaterView.live_pause(detail.response_body.try(&.size) || 0)
        @detail_stale = true
        return false
      end
      id = detail.row.id
      @detail_updated = false # before the read: an update landing after it is asked again
      return false unless fresh = store.get_flow(id)
      @detail = fresh
      @detail_read_at = now
      @detail_stale = false
      load_detail_logs(store, refresh_ws: true)
      drop_detail_cache # content changed → rebuild (windowed) on next render
      drop_detail_bytes
      @detail_scroll = @detail_scroll.clamp(0, detail_scroll_max) # content may have shrunk
      true
    end

    # Complete, on an HTTP/2 (or HTTP/3) connection, and not a socket: a WebSocket over an
    # extended CONNECT keeps its transcript growing under a 200. An update announced since the
    # detail was read (`on_event`) may have rewritten the row, so that one is read whole.
    private def only_frames_grow?(detail : Store::FlowDetail) : Bool
      detail.row.state.complete? && detail.row.status != 101 && !detail.h2_conn_id.nil? &&
        detail.row.connect_protocol.nil? && @detail_ws.nil? && !@detail_updated
    end

    # Bring the open flow's frame log up to date, and rebuild only a pane that shows it. The
    # other half counts while the split is off or too narrow to draw: it comes back as it was.
    private def refresh_detail_frames(store : Store, detail : Store::FlowDetail) : Bool
      return false unless load_detail_frames(store, detail)
      if @detail_pane == :frames || @split_companion.try(&.[0]) == :frames
        drop_detail_cache
        @detail_scroll = @detail_scroll.clamp(0, detail_scroll_max)
      end
      true
    end

    # One UI tick: the refresh `refresh_detail` held back for an open event stream, once its
    # pause is over. True when it refreshed.
    def live_detail_tick(store : Store, now : Time::Instant = Time.instant) : Bool
      @detail_stale && refresh_detail(store, now)
    end

    def scroll_detail(delta : Int32) : Nil
      if detail_navigable?
        detail_move(delta, 0)
      else
        @detail_scroll = (@detail_scroll + delta).clamp(0, detail_scroll_max)
      end
    end

    # Home / End over the open detail: the caret to the LINE's start or end (`dir` < 0 / > 0),
    # extending the selection when `selecting`. False when this pane is not navigable text (the
    # hex dump), so the caller can fall through to the shell's page/jump keys.
    #
    # This pane had NO Home/End of its own, so both fell through to `Runner#page_nav_delta`'s
    # ±JUMP_ROWS and jumped the caret to the top/bottom of the body — and ⇧Home/⇧End did the
    # same and selected NOTHING, while the footer advertised "⇧arrows select". Every other
    # multi-line pane in the tree (Repeater, Notes, Issues, Project, Decoder, Fuzzer, and
    # `ReadPane#motion_key`) already spells Home/End as line-start/line-end with ⇧ extending;
    # this is that same keymap, and ⌃/⌥+Home/End keeps the buffer jump (the controller lets
    # the modified form fall through, matching `TextArea#handle_motion_key`).
    def detail_line_edge(dir : Int32, selecting : Bool = false) : Bool
      return false unless detail_navigable?
      size, line_at = detail_line_source
      return false if size <= 0
      cy = @detail_read.cy.clamp(0, size - 1)
      @detail_read.move_to(cy, dir < 0 ? 0 : line_at.call(cy).size, selecting: selecting)
      ensure_detail_visible(@detail_last_h) if @detail_last_h > 0
      true
    end

    # One screenful of the open detail, for ⇧PgUp/⇧PgDn. Same "minus a couple of rows of
    # overlap" step `ReadPane#motion_key` uses, measured from this pane's own last drawn height.
    def detail_page_rows : Int32
      {@detail_last_h - 2, 1}.max
    end

    # One screenful of the LIST, for PgUp/PgDn: the rows the last frame actually drew (the
    # bar, header and divider, the suggestion row while querying, and the preview split all
    # come off the body height) minus the same two rows of overlap.
    def list_page_rows : Int32
      {@list_last_h - 2, 1}.max
    end

    # True when the detail is at its very top: caret on the FIRST VISUAL ROW of line 0
    # (navigable text) or the scroll offset pinned to 0 (hex dump). Mirrors the list's
    # at_top? so a ↑ here pops focus to the tab bar exactly as it does from the list's
    # first row. The sub-row half matters under wrap: a caret parked three rows into a
    # wrapped line 0 is not at the top, and popping focus from there would skip the very
    # rows the ↑ was asked to walk.
    def detail_at_top? : Bool
      return @detail_scroll == 0 unless detail_navigable?
      @detail_read.cy == 0 && detail_caret_sub == 0
    end

    # The caret's visual row WITHIN its logical line, or 0 when nothing has been laid out
    # yet (hex, or before the first frame published a content width).
    private def detail_caret_sub : Int32
      cw = @detail_last_cw
      return 0 if @detail_hex || cw <= 0 || !detail_wrap?
      size, line_at = detail_line_source
      return 0 if size <= 0 || @detail_read.cy >= size
      detail_layout(@detail_read.cy, cw, line_at).row_of(@detail_read.cx)
    end

    # READ-mode caret move (+ optional shift selection). Arrow keys / detail.up/down
    # route here when the pane is navigable text (not a raw hex dump).
    # Lazy (size + line_at): a vertical step only materialises the destination line —
    # never every BodyLines entry on a multi-MiB body.
    #
    # ↑/↓ step one VISUAL row (see `detail_visual_target`), so they walk the continuation
    # rows the pane is drawing instead of jumping over them to the next line number.
    def detail_move(dr : Int32, dc : Int32, selecting : Bool = false) : Nil
      return unless detail_navigable?
      size, line_at = detail_line_source
      return if size <= 0
      if target = detail_visual_target(dr, size, line_at)
        @detail_read.move_to(target[0], target[1], selecting: selecting)
      else
        @detail_read.move(dr, dc, size, line_at, selecting)
      end
      ensure_detail_visible(@detail_last_h) if @detail_last_h > 0
    end

    # The caret `dr` visual rows away, or nil when this pane has no wrap to walk — hex draws
    # its own fixed rows, and before the first frame there is no content width to have laid
    # anything out at. The caller then steps logical lines, which is what a row is there.
    private def detail_visual_target(dr : Int32, size : Int32,
                                     line_at : Int32 -> String) : {Int32, Int32}?
      return nil if dr == 0 || @detail_hex || @detail_last_cw <= 0 || !detail_wrap?
      Wrap.step_caret(@detail_read.cy, @detail_read.cx, dr, size, line_at,
        detail_layout_fn(@detail_last_cw, line_at), reveal: detail_reveal_active?)
    end

    # Wheel: scroll the viewport by DRAWN rows without moving the caret (READ panes).
    # Still O(viewport) — the anchor walk never counts the pane's total rows (see
    # @detail_scroll_sub) and only the caret's line is materialised.
    def detail_scroll_view(step : Int32) : Nil
      return unless detail_navigable?
      size, line_at = detail_line_source
      return if @detail_last_h <= 0 || size <= 0
      cw = @detail_last_cw
      if cw <= 0 || !detail_wrap?
        return if size <= @detail_last_h
        @detail_scroll = (@detail_scroll + step).clamp(0, size - @detail_last_h)
        @detail_scroll_sub = 0 # no layout to carry a sub-row against (none yet, or wrap is off)
      else
        fn = detail_layout_fn(cw, line_at)
        @detail_scroll = @detail_scroll.clamp(0, size - 1)
        @detail_scroll, @detail_scroll_sub = if step < 0
                                               Wrap.step_back(@detail_scroll, @detail_scroll_sub, -step, fn)
                                             else
                                               Wrap.step_forward(@detail_scroll, @detail_scroll_sub, step, size, fn)
                                             end
        # Every remaining line takes at least one row. Only the last
        # screen can need the expensive layout walk back from EOF.
        if size - @detail_scroll <= @detail_last_h
          mli, msub = Wrap.max_anchor(size, @detail_last_h, fn)
          if @detail_scroll > mli || (@detail_scroll == mli && @detail_scroll_sub > msub)
            @detail_scroll = mli
            @detail_scroll_sub = msub
          end
        end
      end
      # Pull the caret into the window, compared in VISUAL rows: a caret on the anchor LINE
      # can still be several wrapped rows above the anchor ROW, and a line-only clamp would
      # leave it there to drag the view straight back on the next ensure_detail_visible.
      rows = detail_rows(cw, @detail_last_h, size, line_at)
      if rows.empty?
        cy = @detail_read.cy.clamp(0, size - 1)
        @detail_read.sync(cy, @detail_read.cx.clamp(0, line_at.call(cy).size))
        return
      end
      first = rows[0]
      last = rows[rows.size - 1]
      cy = @detail_read.cy
      cx = @detail_read.cx
      if cy < first.li || (cy == first.li && cx < first.a)
        cy, cx = first.li, first.a
      elsif cy > last.li || (cy == last.li && cx > last.b)
        cy, cx = last.li, last.a
      end
      @detail_read.sync(cy, cx.clamp(0, line_at.call(cy).size))
    end

    # `selecting` is the DRAG half: the anchor stays where the press left it and the caret
    # follows the pointer, so a drag over the request/response text selects it — the mouse
    # spelling of the ⇧arrows this pane already had.
    #
    # The hit test is the wrap's inverse, not `@detail_scroll + row`: a screen row is a
    # VISUAL row now, and the continuation rows between it and the anchor are exactly what
    # the old arithmetic skipped.
    def detail_click_to_cursor(rect : Rect, mx : Int32, my : Int32, focused : Bool,
                               selecting : Bool = false) : Nil
      @detail_word_press = nil
      return unless focused && detail_navigable?
      size, line_at = detail_line_source
      return if rect.empty? || size <= 0
      # Render's own numbers, not a re-derivation — see @detail_last_gw. Falls back to the
      # gutter estimate only before the first frame, when nothing has been laid out yet.
      gw = @detail_last_cw > 0 ? @detail_last_gw : detail_gutter_w(rect, size)
      cw = @detail_last_cw > 0 ? @detail_last_cw : {rect.w - gw, 0}.max
      row = my - rect.y
      # A drag above the pane pins to its first visible row — the pointer left the top edge
      # with the button held, which is an upward selection, not a miss.
      if row < 0
        return unless selecting
        row = 0
      end
      rows = detail_rows(cw, rect.h, size, line_at)
      return if rows.empty?
      # `Wrap.row_index` clamps to the row it was given, so a click past the end of a wrapped
      # row stops at the break rather than selecting the next row's first char.
      vr = rows[row]? || rows[rows.size - 1]
      # `+ @detail_xscroll` puts the pointer back into the LINE's column space: it is 0 under
      # wrap and the columns panned off the left edge without it, so a click on a sideways-
      # scrolled line would land that many columns early.
      hit = Wrap.row_pointer(line_at.call(vr.li), nil, vr.a, vr.b,
        mx - (rect.x + gw) + detail_xscroll, reveal: detail_reveal_active?, left: detail_xscroll, width: cw)
      if selecting
        @detail_read.move_to(vr.li, hit.caret, selecting: true) # keeps (or plants) the anchor
      else
        @detail_read.clear_selection
        @detail_read.sync(vr.li, hit.caret)
        character = rows[row]?.try { hit.character }
        @detail_word_press = {mx, my, @detail_pane, vr.li, character}
      end
      ensure_detail_visible(rect.h)
    end

    @detail_word_press = nil.as({Int32, Int32, Symbol, Int32, Int32?}?)

    # Double-click: select the word under the pointer. The hit test is
    # `detail_click_to_cursor`'s (the pane's own wrap + windowed line source), so this only
    # has to supply the word spread. False when the pane is not navigable (the hex dump) or
    # the pointer is on whitespace — the caller then leaves the plain click's caret standing.
    def detail_select_word(rect : Rect, mx : Int32, my : Int32) : Bool
      return false unless detail_navigable?
      size, line_at = detail_line_source
      return false if rect.empty? || size <= 0
      press = @detail_word_press
      unless press && press[0] == mx && press[1] == my && press[2] == @detail_pane && press[3] == @detail_read.cy
        detail_click_to_cursor(rect, mx, my, focused: true)
        press = @detail_word_press
      end
      @detail_word_press = nil
      return false unless character = press.try(&.[4])
      hit = @detail_read.select_word_at_cursor(size, line_at, character: character)
      ensure_detail_visible(rect.h)
      hit
    end

    def detail_copy_text : String
      size, line_at = detail_line_source
      return "" if size <= 0
      expand_jwt_previews(@detail_read.selection_text(size, line_at) || @detail_read.current_line(size, line_at))
    end

    # Every line of the pane, for the "copy the whole pane" fallback `y` takes with nothing
    # selected (`HistoryController#detail_copy`) — the twin of `ReadPane#copy_all`, which every
    # other read pane in the tree already offers. Materialises the text on purpose: it is going
    # to the clipboard, which is one string either way, and the 64KB ceiling plus the
    # "clipped from Nb" note live in `Clipboard`.
    #
    # Off the hot path by construction — one keypress, never a frame — so the lazy line source
    # is walked once here rather than being kept lazy for a caller that needs all of it.
    def detail_copy_all : String
      text = shown_reveal_lines.try(&.join('\n')) || detail_view.copy_text
      expand_jwt_previews(text)
    end

    # The JWT pane draws a long token cut in the middle; what leaves the pane is the token.
    private def expand_jwt_previews(text : String) : String
      @detail_pane == :jwt ? Fmt.expand_tokens(text, @detail_jwts.map(&.token)) : text
    end

    def detail_selection? : Bool
      detail_navigable? && @detail_read.selection?
    end

    def detail_select_line : Nil
      return unless detail_navigable?
      size, line_at = detail_line_source
      return if size <= 0
      @detail_read.select_line(size, line_at)
      ensure_detail_visible(@detail_last_h) if @detail_last_h > 0
    end

    def detail_clear_selection : Nil
      @detail_read.clear_selection
    end

    def detail_navigable? : Bool
      detail = @detail
      return false unless detail
      return false if detail_hex?(detail) # req/resp hex dump — scroll rows, no caret
      true
    end

    # O(1) total + lazy line fetch for caret/scroll/copy on windowed req/resp bodies.
    private def detail_line_source
      if rl = shown_reveal_lines
        {rl.size, ->(i : Int32) { rl[i] }}
      else
        dv = detail_view
        {dv.total, ->(i : Int32) { detail_line_text(dv, i) }}
      end
    end

    # One-entry memo over `DetailView#line_text`. A BODY line is materialised out of the raw
    # capture bytes on EVERY call (`String.new` + `scrub` + `rstrip`), and a single frame asks
    # for the same line up to four times — the row list, the h-scroll clamp, the caret and
    # selection chrome, and the search overdraw. On a minified body that ONE line is megabytes,
    # so the repeat is most of the frame: a 1 MB single-line body cost 16.5 ms per frame with
    # the caret elsewhere in the document and 1.0 ms with this memo.
    #
    # ONE entry, not a cache: every consumer above asks about the same line the draw is on, and
    # a windowful of distinct lines would be a windowful of live megabyte strings.
    #
    # Invalidated exactly where the WRAP memo is (`detail_wrap_reset`, `drop_detail_cache`),
    # for exactly its reason: both are keyed by line INDEX alone, so new content at the same
    # index would otherwise be handed the old line's text — and then the old line's breaks.
    private def detail_line_text(dv : DetailView, i : Int32) : String
      return @detail_text if @detail_text_i == i
      # Plain body lines already keep their exact string in the styled
      # window. Reuse it without retaining a second window of body text.
      styled = @detail_styled_cache[i]?
      text = styled && styled.size == 1 ? styled[0].text : dv.line_text(i)
      @detail_text_i = i
      @detail_text = text
    end

    private def detail_gutter_w(body : Rect, total : Int32) : Int32
      return 0 unless Settings.show_gutter # keep click→cursor mapping aligned with the gutter-less render
      {Gutter.width(total), body.w}.min
    end

    # Keep the caret's VISUAL row inside the pane. Line-indexed scrolling drifts the moment
    # anything wraps — the caret can be on the anchor line and still be a dozen drawn rows
    # off-screen — so the comparison and the re-anchor both happen in rows (Wrap). Falls back
    # to the line-based arithmetic before the first render, when no width is known yet and
    # nothing has been laid out to disagree with.
    private def ensure_detail_visible(view_h : Int32, *, find : Bool = false) : Nil
      return if view_h <= 0
      cy = @detail_read.cy
      cw = @detail_last_cw
      size, line_at = detail_line_source
      if @detail_hex || cw <= 0 || size <= 0 || !detail_wrap?
        if cy < @detail_scroll
          @detail_scroll = cy
        elsif cy >= @detail_scroll + view_h
          @detail_scroll = cy - view_h + 1
        end
        @detail_scroll = 0 if @detail_scroll < 0
        # The horizontal half, and the ONLY way sideways here: this pane has never had an
        # h-scroll binding (`verbs/history.cr` says so), so ⇧←/→ moves the caret and the
        # view has to come with it. Hex draws its own fixed rows and never pans.
        ensure_detail_visible_x(cw, size, line_at, find) unless @detail_hex
        return
      end
      @detail_xscroll = 0 # nothing sits off to the side of a wrapped row
      @detail_scroll = @detail_scroll.clamp(0, size - 1)
      fn = detail_layout_fn(cw, line_at)
      csub = fn.call(cy.clamp(0, size - 1)).row_of(@detail_read.cx)
      @detail_scroll, @detail_scroll_sub =
        Wrap.ensure_visible(@detail_scroll, @detail_scroll_sub, cy.clamp(0, size - 1), csub, view_h, fn)
    end

    # Slide @detail_xscroll so the caret column stays inside [xscroll, xscroll + cw). Only ever
    # reached with wrap off — the wrapped branch above returns before it, and `render` pins the
    # offset to 0 there.
    #
    # `Wrap.row_col` is the measure, not a second one of its own: it is what `Highlight.draw`
    # advances by and what `Highlight.slice_left` consumes the offset in. The pre-wrap pane
    # carried the bug that comes from getting this wrong — a `display_width` clamp scoring a tab
    # as 0 columns clawed the offset back every frame, so a tabbed line's caret could never
    # scroll into view at all. The "is it even too wide" test stops counting at cw + 1 columns,
    # so a multi-MiB minified line is never measured whole just to answer "wider than the pane".
    # THE only writer of `@detail_xscroll`, deliberately. The pre-wrap pane had this AND a
    # per-frame clamp against the widest row on screen, and the two moved the same field in
    # opposite directions: the clamp's ceiling is `widest - cw`, one column short of what an
    # END-OF-LINE caret needs (it sits one past the last char), so on the widest visible line
    # the caret was pushed off the pane and vanished — and on a tabbed line the two measures
    # disagreed outright. Caret-follow needs no help: it resets to 0 the moment the line fits,
    # and otherwise pins the offset inside [curx - cw + 1, curx], which is by construction a
    # valid window into that line. Dropping the clamp also drops an O(widest) walk per frame.
    # `find` is a ^F jump's one call: the match is seated mid-pane (`Wrap.find_xscroll`) rather
    # than at the edge caret-follow would leave it on; later frames then leave it be, since the
    # caret is already inside the window.
    private def ensure_detail_visible_x(cw : Int32, size : Int32, line_at : Int32 -> String,
                                        find : Bool = false) : Nil
      if cw <= 0 || size <= 0
        @detail_xscroll = 0
        return
      end
      line = line_at.call(@detail_read.cy.clamp(0, size - 1))
      reveal = detail_reveal_active?
      if Wrap.draw_width_upto(line, cw + 1, reveal) <= cw
        @detail_xscroll = 0 # the line fits whole — never hold an offset for it
        return
      end
      curx = Wrap.row_col(line, nil, 0, @detail_read.cx.clamp(0, line.size), reveal: reveal)
      if find
        @detail_xscroll = Wrap.find_xscroll(curx, cw)
        return
      end
      @detail_xscroll = curx if curx < @detail_xscroll
      @detail_xscroll = curx - cw + 1 if curx >= @detail_xscroll + cw
      @detail_xscroll = 0 if @detail_xscroll < 0
    end

    # --- detail soft wrap ------------------------------------------------------

    # Ceiling on the detail wrap memo — see RepeaterView::RESP_WRAP_CACHE_CAP, same reasoning.
    DETAIL_WRAP_CACHE_CAP = 512

    # Whether the detail body lays a long line out as continuation rows (`Settings.wrap_lines?`,
    # Preferences ▸ Appearance ▸ Display) or as one row per line with the tail off to the right.
    # Read LIVE at every mapping rather than latched, so the toggle lands on the next frame; the
    # memo survives the flip untouched because a `Wrap::Layout` is a pure function of (line,
    # width) and is simply not consulted while wrap is off.
    private def detail_wrap? : Bool
      Settings.wrap_lines?
    end

    # The h-scroll offset AS THE ACTIVE MODEL SEES IT: the stored field while the pane draws one
    # row per line, 0 while it wraps. Every consumer — the draw's left slice, the caret, the
    # selection band, the click inverse — goes through here, so none of them can act on state
    # the other model owns. The field itself is only reeled in by `ensure_detail_visible_x`,
    # which does not run on an UNFOCUSED pane: without this gate, turning wrap back on while
    # some other pane held focus would slice every wrapped row left by a dead offset.
    private def detail_xscroll : Int32
      detail_wrap? ? 0 : @detail_xscroll
    end

    # Drop the wrap memo and put the anchor back on a first row — BOTH halves of it, since the
    # live preference decides which one is in use. Called from every site that swaps what the
    # pane is showing (a fresh open, a pane/hex/reveal/pretty toggle) — the same sites that used
    # to zero the horizontal offset, which is not a coincidence: those are exactly the moments
    # the old layout stops describing the pane.
    private def detail_wrap_reset : Nil
      @detail_word_press = nil
      @detail_scroll_sub = 0
      @detail_xscroll = 0
      clear_detail_lines
    end

    private def clear_detail_lines : Nil
      @detail_wrap.clear
      @detail_text_i = -1
      @detail_text = ""
      @detail_page = nil
      @drawn_rows = nil
      @drawn_hex_top = nil
      @detail_span_index = nil
      @detail_slices = nil
      clear_search_scans
    end

    # Publish the geometry the active detail pane just drew with, so hit-testing and the
    # scroll walkers key the wrap memo on exactly the width the rows were laid out at.
    private def detail_record_metrics(gw : Int32, cw : Int32) : Nil
      @detail_last_gw = gw
      @detail_last_cw = cw
    end

    private def detail_layout(li : Int32, cw : Int32, line_at : Int32 -> String) : Wrap::Layout
      if @detail_wrap_w != cw
        @detail_wrap.clear
        @detail_wrap_w = cw
        # The sub-row was counted at the old width; a wider pane may give its line fewer rows,
        # and `ensure_detail_visible` would compare the caret against the stale one for a frame.
        @detail_scroll_sub = 0
      end
      if hit = @detail_wrap[li]?
        return hit
      end
      @detail_wrap.clear if @detail_wrap.size >= DETAIL_WRAP_CACHE_CAP
      @detail_wrap[li] = Wrap.layout(line_at.call(li), cw, reveal: detail_reveal_active?)
    end

    private def detail_layout_fn(cw : Int32, line_at : Int32 -> String) : Int32 -> Wrap::Layout
      ->(i : Int32) { detail_layout(i, cw, line_at) }
    end

    # A wheel event, hit test and render can all ask for the same
    # mapping. It stores indices only and expires with the line source.
    private record PageKey, top : Int32, sub : Int32, width : Int32, height : Int32, total : Int32, wrap : Bool
    @detail_page : {PageKey, Array(Wrap::Row)}?

    # The detail pane's drawn rows for an `h`-row viewport at content width `cw`. Without wrap
    # this is the identity the pane had before it learned to wrap — one row per logical line
    # from the anchor, holding the WHOLE line — and the horizontal offset is applied at the
    # draw instead (see `render_detail_body`), which is what keeps every consumer of these rows
    # (the click inverse, the caret, the selection band, the search overdraw) on one model.
    private def detail_rows(cw : Int32, h : Int32, size : Int32,
                            line_at : Int32 -> String) : Array(Wrap::Row)
      return [] of Wrap::Row if size <= 0 || h <= 0 || cw <= 0
      wrap = detail_wrap?
      @detail_scroll = @detail_scroll.clamp(0, wrap ? size - 1 : {size - h, 0}.max)
      key = PageKey.new(@detail_scroll, wrap ? @detail_scroll_sub : 0, cw, h, size, wrap)
      if cached = @detail_page
        return cached[1] if cached[0] == key
      end
      rows = if wrap
               Wrap.rows(@detail_scroll, @detail_scroll_sub, h, size, detail_layout_fn(cw, line_at))
             else
               Wrap.plain_rows(@detail_scroll, h, size, line_at)
             end
      @detail_page = {key, rows}
      rows
    end

    # ^G go-to-line in the detail view: scroll so 1-based line `n` is at the top
    # (interpreted in the active pane/mode — request/response/frames/hex row). Hex
    # has no caret; in navigable (cursor-tracked) modes, sync @detail_read too —
    # otherwise the first ↑/↓ after the jump moves from the caret's stale pre-jump
    # position instead of the line just jumped to.
    #
    # `cx` is a ^F match's char index: the anchor lands on the VISUAL row holding it, so a hit
    # deep inside one minified body line is on screen rather than its line's first rows.
    def goto_detail_line(n : Int32, cx : Int32 = 0) : Nil
      if detail_navigable?
        size, line_at = detail_line_source
        return if size <= 0
        cy = (n - 1).clamp(0, size - 1)
        line = line_at.call(cy)
        cx = Wrap.find_jump_cx(line, cx) unless detail_wrap? # too long to pan to: the line start
        @detail_read.sync(cy, cx > 0 ? cx.clamp(0, line.size) : 0)
        @detail_scroll = cy
        # ^G (cx 0) names a LOGICAL line, so lands on its first visual row; with wrap off the
        # ensure pans sideways to the column instead, the match mid-pane.
        @detail_scroll_sub = detail_caret_sub
        ensure_detail_visible(@detail_last_h, find: cx > 0) if @detail_last_h > 0
      else
        @detail_scroll = (n - 1).clamp(0, detail_scroll_max)
      end
    end

    # The two-slot memo covers a single wrapped line. A viewport of
    # short lines would evict each one before the next frame.
    @short_scans : Hash(Int32, Wrap::SearchMemo)?

    private def search_scan(li : Int32, text : String) : Wrap::SearchMemo
      return @detail_search_memo if text.bytesize > 256 || @search_hl.bytesize > 256
      scans = @short_scans ||= {} of Int32 => Wrap::SearchMemo
      scans.clear if scans.size >= 128 && !scans.has_key?(li)
      scans[li] ||= Wrap::SearchMemo.new
    end

    private def clear_search_scans : Nil
      @detail_search_memo.clear
      @short_scans = nil
    end

    def search_hl=(q : String) : Nil
      clear_search_scans if q.empty?
      @search_hl = q
      @last_search = q unless q.empty? # the prompt clears to "" on close; a narrow wants the query
    end

    # Is the open flow's MESSAGES pane on screen? Gates the narrow verb.
    def messages_pane? : Bool
      @detail_pane == :messages && !@detail_ws.nil?
    end

    # Narrow the MESSAGES pane to the last ^F query, or restore the full window. Returns the toast.
    def toggle_ws_narrow(store : Store) : String
      return "narrow: open the MESSAGES pane of a WebSocket flow first" unless messages_pane?
      if @ws_narrow
        @ws_narrow = nil
      else
        return "narrow: search the messages with ^F first" if @last_search.empty?
        return "narrow: the ^F query holds a control character" unless QL.ws_message_cond(@last_search, regex: false)
        @ws_narrow = @last_search
      end
      load_detail_logs(store)
      drop_detail_cache
      @detail_scroll = 0
      @split_marks.clear
      detail_wrap_reset
      @detail_read.reset
      if q = @ws_narrow
        "messages: #{@detail_ws_total} of #{@ws_narrow_of} match “#{q}”"
      else
        "messages: showing all #{@detail_ws_total}"
      end
    end

    # Reveal-whitespace renders on a separate path with a different (usually much
    # shorter) line count than the normal/pretty view, so toggling it must reset
    # the scroll offset — otherwise a stale offset left over from scrolling the
    # longer view blanks the revealed pane (it has nothing to render that far down).
    # Change-detected because the runner pushes this every frame.
    def reveal=(on : Bool) : Nil
      return if @reveal == on
      @reveal = on
      @detail_revision += 1
      @detail_scroll = 0
      @split_marks.clear
      # Reveal renders on its own line space, so the memo (keyed only by line index and
      # width) would hand the new path the OLD lines' layouts. drop_detail_cache is not on
      # this path — it clears the windowed view, which reveal doesn't use — so reset here.
      detail_wrap_reset
      @detail_read.reset
    end

    # Pretty toggle feeds `build_detail_view`, so a change must drop the windowed
    # cache (unlike reveal/hex, which render on separate paths). Change-detected
    # because the runner pushes this every frame.
    def pretty=(on : Bool) : Nil
      return if @pretty == on
      @pretty = on
      drop_detail_cache
      @detail_scroll = 0 # reflow changes the line count → a stale offset could blank the pane (like hex/pane toggles)
      @split_marks.clear
      detail_wrap_reset
      @detail_read.reset
    end

    # Pretty is on over a body it cannot reflow: the pane looks the same and its chip still
    # offers `p:pretty`, while the Display card shows the flag ●. The toggle names it instead.
    def pretty_missing? : Bool
      return false unless @pretty && @detail && !hex_view? && !log_pane?
      !detail_view.pretty
    end

    # The detail's hex dump is showing (the FRAMES pane never draws one).
    def hex_view? : Bool
      @detail_hex && !log_pane?
    end

    def unicode_decoded? : Bool
      @decode_unicode
    end

    # Whether the open pane holds JSON `\uXXXX` escapes `u` could decode. The footer names the
    # key only then — the condition the strip's old `u:decode` chip appeared under.
    def detail_unicode_offer? : Bool
      return false if @detail.nil?
      detail_view.unicode_escape_count > 0
    end

    # Decode JSON Unicode escapes on demand, retaining the wire spelling in storage and
    # request write-back.
    def toggle_unicode_decoding : Nil
      @decode_unicode = !@decode_unicode
      drop_detail_cache
      @detail_scroll = 0
      @split_marks.clear
      detail_wrap_reset
      @detail_read.reset
    end

    # The combined bytes and their whitespace view have the same lifetime.
    # Release both as soon as the pane or its source changes.
    private def drop_detail_bytes : Nil
      @detail_hex_bytes = nil
      @reveal_lines = nil
    end

    private def reveal_lines : Array(String)?
      @reveal_lines ||= detail_pane_bytes.try { |bytes| Reveal.lines(bytes) }
    end

    def detail_search_lines(query : String) : Array(Int32)
      return detail_search_hits(query).map(&.[0]).uniq! if query.empty?
      return [] of Int32 if hex_view?
      if rl = shown_reveal_lines
        return Wrap.search_lines(rl.size, query) { |i| Wrap::SearchLine.new(rl[i]) }
      end
      lines = [] of Int32
      detail_view.each_match(query, first_only: true) { |i, _| lines << i }
      lines
    end

    # ^F hits per occurrence as `{line, char index}` (see `Wrap.search_hits`).
    def detail_search_hits(query : String) : Array({Int32, Int32})
      # FRAMES has no hex view, so it renders as text even when @detail_hex is set —
      # match the render/goto predicate so search agrees (not a bare @detail_hex).
      # An empty query stands for the reflected values while those are marked.
      return reflect_marks.try(&.positions) || [] of {Int32, Int32} if query.empty?
      return [] of {Int32, Int32} if hex_view?
      # Reveal-whitespace renders on its OWN line space (raw head+body bytes) with its own
      # scroll bounds (detail_scroll_max). Search must scan reveal_lines so the hit indices
      # match what goto_detail_line scrolls to — mirroring the hex exclusion above (the
      # decoded/pretty detail_view has a different line count, so its indices would scroll wrong).
      if rl = shown_reveal_lines
        return Wrap.search_hits(rl.size, query) { |i| Wrap::SearchLine.new(rl[i]) }
      end
      hits = [] of {Int32, Int32}
      detail_view.each_match(query, first_only: false) { |i, at| hits << {i, at} }
      hits
    end

    private def detail_scroll_max : Int32
      if @detail_hex && (bytes = detail_pane_bytes)
        {HexView.rows(bytes.size, @detail_hex_cols) - 1, 0}.max
      elsif rl = shown_reveal_lines
        {rl.size - 1, 0}.max
      else
        {detail_view.total - 1, 0}.max
      end
    end

    # The reveal line space, but only while the body is DRAWN from it — the answer
    # `reveal_active?` gives the renderer, so the caret, scroll bounds, ^F and copy walk the
    # lines on screen. `@reveal && reveal_lines` was not that: `@reveal` is a global pref and
    # `reveal_lines` has raw bytes behind any request/response pane, so on a PNG response or
    # a gRPC tree the screen showed the placeholder / the decoded tree while ↓ walked
    # thousands of invisible raw lines, the gutter caret vanished, ^F scrolled the tree to
    # reveal-space indices and `y` copied bytes the operator never saw.
    private def shown_reveal_lines : Array(String)?
      return nil unless @reveal
      detail = @detail
      return nil unless detail
      return nil unless reveal_active?(detail_hex?(detail), detail_view)
      reveal_lines
    end

    private def detail_reveal_active? : Bool
      !shown_reveal_lines.nil?
    end

    # Whether the current pane supports the hex view (raw request/response bytes;
    # the FRAMES pane is a synthetic log, not raw bytes).
    private def detail_hex?(detail : Store::FlowDetail) : Bool
      @detail_hex && !log_pane?
    end

    # Combined head+body bytes for the current pane (the hex source), cached — built
    # only while hex is shown, invalidated on detail/pane change.
    private def detail_pane_bytes : Bytes?
      return @detail_hex_bytes if @detail_hex_bytes
      detail = @detail
      return nil unless detail
      head, body = case @detail_pane
                   when :response      then {detail.response_head, detail.response_body}
                   when :request       then {detail.request_head, detail.request_body}
                   when :original      then @detail_original || {nil, nil}
                   when :original_resp then @detail_original_resp || {nil, nil}
                   when :interim       then {@detail_interims.try(&.wire), nil}
                   else                     {nil, nil} # messages/frames/events: no raw-bytes hex
                   end
      @detail_hex_bytes = combine_bytes(head, body)
    end

    # The INTERIM pane: each 1xx head in wire order, styled like a response head (one the client
    # never received says so above it), and the cap's sentence when the origin sent more than
    # gori kept. Bounded by `Store::Interims`, so it is
    # built eagerly like the other log panes.
    private def interim_view(interims : Store::Interims) : DetailView
      lines = [] of Highlight::Line
      interims.heads.each_with_index do |h, i|
        lines << Highlight::Line.new if i > 0
        lines << [Highlight::Span.new("— not relayed to the client —", Theme.yellow)] unless h.relayed?
        lines.concat(Highlight.message(h.head, nil, false))
      end
      trailer = [] of Highlight::Line
      if note = interims.omitted_note
        trailer << Highlight::Line.new
        trailer << [Highlight::Span.new("— #{note} —", Theme.yellow)]
      end
      DetailView.new(lines, EMPTY_BODY, :text, trailer)
    end

    # The footer sentence naming the rules that changed this flow, by `Rules.rule_phrase` while
    # the rule still exists; a rule since deleted keeps its scope and id (neither is reused).
    # It points at the pane of each side a rule changed whose original is offered — ORIGINAL for
    # the request, ORIGINAL RESP for the response — and never at the other side's: a request
    # edited at Intercept beside a response rule has an ORIGINAL that holds no rule's input.
    # A WebSocket rule's messages record the rules but not the bytes before.
    private def rewrite_note(store : Store, flow_id : Int64, refs : Array(Store::RuleRef)) : String
      rules = Rules.merged(store)
      names = refs.map do |ref|
        word = Rules.scope_word(ref.scope)
        rule = rules.find { |r| r.scope == ref.scope && r.id == ref.id }
        rule ? "#{word} rule #{Rules.rule_phrase(rule)}" : "#{word} rule ##{ref.id} (deleted)"
      end
      panes = store.rule_hit_sides(flow_id).compact_map do |side|
        if side.request?
          "ORIGINAL" if @detail_original
        else
          "ORIGINAL RESP" if @detail_original_resp
        end
      end
      # No names: only rules an imported archive numbered on another install (`ProjectArchive`).
      "! rewritten by Match&Replace#{": " unless names.empty?}#{names.join(", ")}" \
      "#{" — the bytes before are in #{panes.join(" and ")}" unless panes.empty?}"
    end

    private def combine_bytes(head : Bytes?, body : Bytes?) : Bytes?
      return nil if head.nil? && (body.nil? || body.empty?)
      return head || Bytes.empty if body.nil? || body.empty?
      return body if head.nil?
      io = IO::Memory.new(head.size + body.size)
      io.write(head)
      io.write(body)
      io.to_slice
    end

    # The detail sub-panes, in order: REQUEST → RESPONSE → MESSAGES (a captured socket
    # transcript) → decoded-protocol panes (SAML/JWT/GRAPHQL/PARAMS, each present only when the
    # flow carries one) → EVENTS (sse) → FRAMES (intercepted h2). Everything after RESPONSE is
    # conditional, so a plain HTTP flow still has exactly two. ←/→ walk this chain; Tab cycles it.
    private def detail_panes : Array(Symbol)
      panes = [:request, :response]
      # INTERIM: the 1xx heads (a 103 Early Hints, a 100 Continue) the origin sent ahead of
      # RESPONSE, beside the response they preceded.
      panes << :interim if @detail_interims
      # ORIGINAL: the client's request before the operator's Intercept edit (#1378). REQUEST
      # stays what went upstream; this is what it replaced. ORIGINAL RESP: the origin's
      # response before a rule or the operator's edit (V54); RESPONSE is what the client got.
      panes << :original if @detail_original
      panes << :original_resp if @detail_original_resp
      # MESSAGES: the socket transcript, right after the handshake it belongs to, and a pane
      # of its OWN rather than a relabelling of :response. The handshake response head is
      # where the server says which subprotocol and which extensions (permessage-deflate) it
      # accepted, plus any Set-Cookie it issued on the upgrade — taking the slot deleted all
      # of that from the only surface an operator works a socket in, while `gori run show`
      # kept printing it under its own heading. Two panes and two labels is what the
      # mislabelling hazard actually asked for; hiding the head was never the fix.
      panes << :messages if @detail_ws
      panes.concat(decoded_panes)
      panes << :events if @detail_sse # parsed SSE events (text/event-stream response)
      panes << :frames if @detail_frames
      panes
    end

    # --- split detail ---------------------------------------------------------
    # A detail pane this wide (the framed interior) draws two halves: the request side on the
    # left, everything else on the right. ←/→ walk the same chain as ever; only what is drawn
    # changes. The focused half is the full detail renderer (caret, selection, hex, search);
    # the other is a read-only view of the last pane its side showed, from where it was left.
    DETAIL_SPLIT_MIN_W = 122

    # Whether the pane last drawn was wide enough to split, for a caller that reports on the
    # toggle (`Runner#toggle_detail_split`).
    def split_room? : Bool
      @split_room
    end

    # The panes that draw in the left half: a request, as sent or as the client wrote it.
    SPLIT_LEFT_PANES = {:request, :original}

    # Whether `rect` (the detail's interior) is split. Width and the setting, nothing else.
    def split_detail?(rect : Rect) : Bool
      Settings.history_split_detail? && rect.w >= DETAIL_SPLIT_MIN_W
    end

    # The same answer where no rect is at hand, from the width the detail or list last drew at.
    private def split_enabled? : Bool
      Settings.history_split_detail? && @split_room
    end

    # The divider's column: the middle of `rect`.
    private def split_divider_x(rect : Rect) : Int32
      rect.x + rect.w // 2
    end

    # Which half the focused pane draws in.
    private def split_focus_left? : Bool
      SPLIT_LEFT_PANES.includes?(@detail_pane)
    end

    # The pane the other half shows: its side's last pane, else that side's first.
    def split_companion_pane : Symbol
      want = split_focus_left? ? @split_right : @split_left
      return want if detail_panes.includes?(want)
      split_focus_left? ? :response : :request
    end

    # The two cards under a split — {left, right}, a column apart like the Repeater's — above
    # the footer, whose rows follow the cards' bottom border with no rule of their own.
    private def split_cards(inner : Rect, footer_rows : Int32) : {Rect, Rect}
      h = inner.h - footer_rows
      dx = split_divider_x(inner)
      {Rect.new(inner.x, inner.y, dx - inner.x, h), Rect.new(dx + 1, inner.y, inner.right - dx - 1, h)}
    end

    # {focused card, other card}.
    private def split_focus_cards(inner : Rect, footer_rows : Int32 = detail_footer_fit(inner).size) : {Rect, Rect}
      left, right = split_cards(inner, footer_rows)
      split_focus_left? ? {left, right} : {right, left}
    end

    # A card's text rows, or nil when it has none.
    private def card_text(card : Rect) : Rect?
      t = card.inset(1, 1)
      t.w > 0 && t.h > 0 ? t : nil
    end

    # Whether the last drawn detail was split — the controller frames the shell plain then,
    # because the focused CARD carries the gold, as the Repeater's panes do.
    def split_shown? : Bool
      split_enabled?
    end

    # The text rect of the half NOT focused, or nil when the detail is not split. Read by the
    # controller's click hit-test: a click there focuses that pane.
    def split_companion_rect(inner : Rect) : Rect?
      return nil unless split_detail?(inner)
      card_text(split_focus_cards(inner)[1])
    end

    # Focus the pane the other half shows (a click on it).
    def focus_split_companion : Nil
      set_detail_pane(split_companion_pane)
    end

    # The other half's content: the pane's own DetailView, built as if it were focused (the
    # builder reads `@detail_pane` and nothing it writes), memoised until the detail cache drops.
    private def split_companion_view(pane : Symbol) : DetailView
      if (c = @split_companion) && c[0] == pane
        return c[1]
      end
      focused = @detail_pane
      @detail_pane = pane
      dv = begin
        build_detail_view
      ensure
        @detail_pane = focused
      end
      @split_companion = {pane, dv}
      dv
    end

    # The other half, read-only: no caret, no selection, no search band, from the line it was
    # left at. Wraps like the focused half (`Settings.wrap_lines?`), else clips at its edge.
    private def render_split_companion(screen : Screen, r : Rect) : Nil
      pane = split_companion_pane
      dv = split_companion_view(pane)
      total = dv.total
      gw = Settings.show_gutter ? {Gutter.width(total), r.w}.min : 0
      cw = {r.w - gw, 0}.max
      return if cw <= 0 || total <= 0
      li = (@split_marks[pane]?.try(&.[0]) || 0).clamp(0, total - 1)
      marks = companion_marks(dv)
      companion_rows(dv, {pane, li, cw, r.h, detail_wrap?}).each_with_index do |(vr, row), i|
        y = r.y + i
        draw_detail_gutter(screen, r.x, y, gw, vr, false)
        Highlight.draw(screen, r.x + gw, y, row, width: cw)
        marks.try { |m| m.paint(screen, r.x + gw, y, row, vr.li, vr.a, vr.b, cw) { dv.line_text(vr.li) } }
      end
    end

    # {pane, first line, content width, height, wrapped?}: what the other half's rows depend on
    # besides its DetailView, whose rebuild drops them (`drop_detail_cache`).
    alias CompanionKey = {Symbol, Int32, Int32, Int32, Bool}

    # The other half's rows, styled and cut to what is drawn. Kept across frames: it never
    # scrolls, and a minified body is ONE line, so wrapping it per frame walked the whole body
    # each time (43% of a core for an idle 8 MB response, with the proxy on the same thread).
    private def companion_rows(dv : DetailView, key : CompanionKey) : Array({Wrap::Row, Highlight::Line})
      if (memo = @companion_rows) && memo[0] == key
        return memo[1]
      end
      _, li, cw, h, wrap = key
      rows = [] of {Wrap::Row, Highlight::Line}
      while rows.size < h && li < dv.total
        text = dv.line_text(li)
        styled = dv.line_at(li)
        lay = Wrap.layout(text, cw, limit: h - rows.size) if wrap
        (lay ? {lay.rows, h - rows.size}.min : 1).times do |sub|
          a, b = lay ? {lay.start_of(sub), lay.end_of(sub)} : {0, text.size}
          rows << {Wrap::Row.new(li, sub, a, b), Highlight.slice_chars(styled, a, b)}
        end
        li += 1
      end
      @companion_rows = {key, rows}
      rows
    end

    # The split's chrome: two cards, the focused one gold while the detail holds focus at
    # either level, the pane chips on each card's top border (`detail_chip_layout`), and the
    # mode word at the focused card's right end. Returns the focused card's text rect.
    private def render_split_chrome(screen : Screen, rect : Rect, focused : Bool, strip_focused : Bool,
                                    mode : String, cards : {Rect, Rect}) : Rect
      fc, oc = cards
      Frame.card(screen, oc, bg: Theme.bg, border: Theme.border)
      Frame.card(screen, fc, bg: Theme.bg, border: Frame.pane_border(focused || strip_focused))
      chips_end, _ = render_detail_chips(screen, rect, strip_focused)
      mx = fc.right - 2 - (mode.size + 2)
      screen.text(mx, rect.y, " #{mode} ", Theme.muted, Theme.bg) if !mode.empty? && mx > chips_end
      card_text(fc) || Rect.new(fc.x + 1, fc.y + 1, 0, 0)
    end

    # Everything a split draws but the focused card's text: both cards, the footer under them,
    # and the other card's read-only view. Returns the focused card's text rect.
    private def render_split(screen : Screen, rect : Rect, focused : Bool, strip_focused : Bool, mode : String) : Rect
      lines = detail_footer_fit(rect)
      cards = split_focus_cards(rect, lines.size)
      body = render_split_chrome(screen, rect, focused, strip_focused, mode, cards)
      render_split_footer(screen, rect, lines)
      card_text(cards[1]).try { |other| render_split_companion(screen, other) }
      body
    end

    # The footer under the cards: the same lines as the unsplit strip, across the full width.
    private def render_split_footer(screen : Screen, rect : Rect, lines : Array(Highlight::Line)) : Nil
      render_detail_stats(screen, rect)
      y = rect.bottom - lines.size
      lines.each_with_index do |line, i|
        Highlight.draw(screen, rect.x + 1, y + i, line, width: {rect.w - 2, 0}.max)
      end
    end

    # The decoded-protocol panes the opened flow carries, in chip order (each ivar was filled
    # by decode_protocols; nil/empty means not offered).
    private def decoded_panes : Array(Symbol)
      panes = [] of Symbol
      panes << :saml if @detail_saml                                     # decoded SAML XML (request/response)
      panes << :jwt unless @detail_jwts.empty?                           # located + decoded JWT(s)
      panes << :graphql if @detail_graphql || !@detail_graphql_ws.empty? # parsed GraphQL operation (body or WS frames)
      panes << :ws_proto unless @detail_ws_proto.empty?                  # Socket.IO / SignalR / MQTT / STOMP / SockJS / Action Cable frames
      panes << :rpc if @detail_rpc                                       # JSON-RPC / MCP calls paired with replies
      panes << :llm if @detail_llm                                       # an LLM API call, a stream reassembled
      panes << :params if @detail_form                                   # decoded form/multipart params
      panes
    end

    private def frames_pane_label : String
      @detail.try(&.http_version) == "HTTP/3" ? "FRAMES (h3)" : "FRAMES (h2)"
    end

    # The chip label for a detail pane (MESSAGES only for a flow with a captured socket
    # transcript; frames only exist for an intercepted h2 connection).
    private def detail_pane_label(pane : Symbol) : String
      case pane
      when :frames then frames_pane_label
      when :events then "EVENTS (sse)"
      when :jwt    then @detail_jwts.size > 1 ? "JWT (#{@detail_jwts.size})" : "JWT"
        # The panes whose chip is simply their name.
      when :saml, :graphql, :params, :original, :original_resp, :interim, :llm then pane.to_s.upcase.sub('_', ' ')
      when :rpc                                                                then rpc_pane_label
        # Named after the FRAMING, not after gori's module — an operator working a Socket.IO
        # app is looking for a chip that says Socket.IO. Fixed for the life of the opened flow
        # (see decode_protocols); "WS PROTO" only until the first rebuild names one.
      when :ws_proto then @ws_proto_label || "WS PROTO"
        # No `(N)` here, unlike JWT: a JWT set is fixed once the bytes are captured, while a live
        # socket's total moves on every poll (`refresh_detail` does not early-return for one) —
        # and the label's WIDTH places every chip to its right, so a count crossing 9→10 would
        # shift the mode chips out from under a pointer already on its way to one. The total is
        # inside the pane anyway, in `log_head`'s "showing the latest N of M".
      when :messages then "MESSAGES"
      when :response then "RESPONSE"
      else                "REQUEST"
      end
    end

    private def rpc_pane_label : String
      ex = @detail_rpc
      return "RPC" unless ex
      return "A2A" if JsonRpc.a2a?(ex)
      JsonRpc.mcp?(ex) ? "MCP" : "RPC"
    end

    private def set_detail_pane(pane : Symbol) : Nil
      @split_marks[@detail_pane] = {@detail_scroll, @detail_read.cy}
      SPLIT_LEFT_PANES.includes?(pane) ? (@split_left = pane) : (@split_right = pane)
      # The split already built what the other half shows: the two halves trade views, so a
      # step across the split does not parse both bodies again.
      left, shown = @detail_pane, @detail_cache
      arriving = @split_companion.try { |(held, dv)| dv if held == pane }
      @detail_pane = pane
      @detail_scroll = 0
      detail_wrap_reset
      drop_detail_cache # pane switch changes the content
      drop_detail_bytes
      if arriving && shown
        @detail_cache = arriving
        @split_companion = {left, shown}
      end
      @detail_read.reset
      # Restore where the operator left this pane (split or single-pane alike); open_detail
      # clears @split_marks when switching flows.
      if mark = @split_marks[pane]?
        @detail_scroll = mark[0]
        @detail_read.move_to(mark[1], 0)
      end
    end

    # Public wrapper around the private set_detail_pane — lets the Runner switch
    # panes from a chip click (it ignores an unknown/inactive pane symbol).
    def set_detail_pane_public(pane : Symbol) : Nil
      set_detail_pane(pane) if detail_panes.includes?(pane)
    end

    # Which pane is on screen. Read by the item step so it can carry the pane you are
    # reading into the next flow — comparing one pane across rows is what stepping is FOR,
    # and `open_detail_id` resets to `initial_detail_pane` on every open. `set_detail_pane_public`
    # is the other half: it declines a pane the new flow does not offer, so a step off a JWT
    # request onto one without a token lands on that flow's opening pane rather than nothing.
    def detail_pane : Symbol
      @detail_pane
    end

    # Two-level detail focus: the chip row (:strip) vs the caret/text body (:body).
    # ←/→ switch panes at the strip level and move the caret at the body level; the
    # split is invisible to the verb layer (current_scope keys off @overlay only).
    def detail_strip_focus? : Bool
      @detail_focus == :strip
    end

    def set_detail_focus(f : Symbol) : Nil
      @detail_focus = f
    end

    # Tab: cycle forward through the panes, wrapping back to REQUEST.
    def toggle_pane : Nil
      panes = detail_panes
      i = panes.index(@detail_pane) || 0
      set_detail_pane(panes[(i + 1) % panes.size])
    end

    # ←/→ navigation: step one pane in `dir` (+1 forward along `detail_panes`, −1 back).
    # Returns false when it would step off an end — the Runner closes the detail on a
    # left-past-REQUEST (back to the list) and no-ops a right-past-FRAMES.
    def detail_pane_advance(dir : Int32) : Bool
      panes = detail_panes
      i = (panes.index(@detail_pane) || 0) + dir
      return false if i < 0 || i >= panes.size
      set_detail_pane(panes[i])
      true
    end

    # --- rendering -----------------------------------------------------------

    def render_list(screen : Screen, rect : Rect, focused : Bool = true, *,
                    listen : {String, Int32}? = nil, capturing : Bool = true) : Nil
      return if rect.empty?
      @split_room = rect.w >= DETAIL_SPLIT_MIN_W # the open lands before the detail ever draws
      list_rect, preview_rect = list_split(rect)
      # No preview pane at this size (or after a resize down — list_split collapses it below
      # rect.h 12, i.e. any terminal under 20 rows) ⇒ snap focus back to the list, or
      # move()/scroll would route arrows to an invisible pane and freeze list navigation.
      # HistoryController#refresh_preview re-homes focus when the preview PREF goes off; the
      # SIZE removing the pane has no other place to be heard (mirrors ProbeView#render).
      @preview_focus = :list if preview_rect.nil?
      render_list_body(screen, list_rect, focused, listen: listen, capturing: capturing)
      render_preview_pane(screen, preview_rect, focused) if preview_rect
    end

    # The list, then the `↓` dropdown OVER it. Split so the popup is drawn last unconditionally:
    # the body below returns early on several paths (no rows, the empty-state card), and a
    # dropdown that vanished exactly when the filter matched nothing would be missing from the
    # one moment an operator is most likely to be fixing a query.
    private def render_list_body(screen : Screen, rect : Rect, focused : Bool, *,
                                 listen : {String, Int32}? = nil, capturing : Bool = true) : Nil
      return if rect.empty?
      render_list_rows(screen, rect, focused, listen: listen, capturing: capturing)
      render_query_popup(screen, rect, list_top(rect), QUERY_PREFIX)
    end

    @first_visible_id : Int64?

    # Offsets alone miss a prepend at the live edge, and a prepend
    # above a held selection changes the offset without moving any text.
    private def hint_list_scroll(screen : Screen, body : Rect) : Nil
      previous, @first_visible_id = @first_visible_id, @rows[@scroll]?.try(&.id)
      return unless previous && previous != @first_visible_id && @first_visible_id
      if index = index_of(previous)
        screen.hint_scroll(body, @scroll - index)
      end
    end

    # Share the table geometry and viewport, without entering the preview,
    # query popup or the ordinary row renderer. The mask owns every data cell.
    def render_masked_list(screen : Screen, rect : Rect, focused : Bool, mask) : Nil
      return if !mask || rect.empty? || rect.h < 3
      render_list_rows(screen, rect, focused, mask: mask)
    end

    private def render_list_rows(screen : Screen, rect : Rect, focused : Bool, *,
                                 listen : {String, Int32}? = nil, capturing : Bool = true, mask = nil) : Nil
      hdr_y = rect.y + 1
      unless mask
        sync_seen
        render_ql_bar(screen, rect)
        if @querying
          render_query_suggestions(screen, rect, hdr_y, QUERY_HINT)
          hdr_y += 1
        end
      end

      # Colormarker's `strip` column: ONE cell of colour between the cursor gutter (rect.x,
      # which already carries ▎/▌) and TIME, plus a one-column gap so the swatch does not fuse
      # with the cursor bar into a single two-cell block of mixed colour.
      #
      # Reserved ONLY while an enabled `strip` rule exists. Always-on would charge EVERY session
      # two columns of the fixed left block for a default-hidden feature — and at 65 columns
      # those two are the DUR column. The cost is that arming a strip rule shifts the columns by
      # two, which happens on a deliberate edit on another tab and IS the feedback that the rule
      # took; this list already relayouts on width (the STA/TYPE/SIZE/DUR cluster) and on `/`
      # (the suggestion row). It also means a HistoryView with no engine renders exactly as it
      # did before this feature existed.
      sw = !mask && @colormarker.try(&.strip_active?) ? STRIP_W : 0
      strip_x = rect.x + 1
      time_x = rect.x + 1 + sw
      # TIME gives up its date before PATH gives up cells (#1376): at 80 columns the full
      # `MM-DD HH:MM:SS` left PATH about ten cells, which is the column an operator reads a
      # row BY. The date matters across days; the path matters on every row.
      short_time = compact_time?(rect, sw)
      method_x = time_x + (short_time ? TIME_SHORT_W : TIME_W)
      # +9, not +8: METHOD keeps its full 8 cells and this buys the BLANK COLUMN
      # between them. The clamp below is what stops a long token bleeding, but a method that
      # exactly FILLS the cell — `PROPFIND`, `CHECKOUT`, both WebDAV/DeltaV verbs this tool is
      # pointed at — then sat flush against the label and the two columns read as one token:
      # `PROPFINDHTTPS`. Not clipping and being legible are different properties, and the cell
      # was only buying the first.
      #
      # The gap is paid for out of PROTO's own span rather than by widening the fixed left
      # block, so `host_x` does not move and no terminal loses a column of HOST/PATH for it:
      # `Proto::Kind#label` is a closed set whose longest member is 5 (`HTTPS`/`GRPCS`), as is
      # the `STUB` that displaces it, so its 6-cell span still leaves PROTO the same one-column gap
      # before HOST that METHOD now has. A label longer than 6 would be the thing to re-check
      # here — there is no `width:` on the PROTO draw, by the same closed-set argument.
      proto_x = method_x + 9
      host_x = proto_x + 6
      # Right cluster STA · SRC · TYPE · SIZE · DUR (status code, provenance, response MIME,
      # size, latency — frequently-scanned), anchored to the right edge and sized to FIT:
      # STA outlives the rest, which drop when the pane is too narrow to also keep HOST+PATH
      # legible, so the cluster never spills past the frame. (Each span includes its trailing
      # 1-col gap.) HOST+PATH split the rest. STA itself drops only when even three cells will
      # not fit inside the frame — see `show_status`.
      #
      # The offsets used to be hand-computed constants off `status_x` (+4/+11/+18), which meant
      # inserting a column here was three arithmetic edits with nothing to catch a missed one.
      # They are a running accumulator now, so a future column costs one grant and one line.
      #
      # SRC is granted FIRST — right after the always-on STA — which makes it the LAST to drop.
      # It answers "did the target's client really send this, or did gori?", and a marker that
      # falls off a narrow terminal is a marker that lets someone screenshot a Repeater send as
      # if it were captured traffic. That is the same argument that keeps `STUB` inside the
      # fixed-width PROTO column; this one lives in the cluster, so priority is the lever it has.
      cluster_w = 4                                           # STA (3-digit code + gap)
      spare = rect.right - host_x - HOST_PATH_MIN - cluster_w # HOST+PATH are reserved first
      if show_src = spare >= 6
        cluster_w += 6
        spare -= 6
      end
      # User-defined columns (#819) are granted right after SRC — ahead of TYPE/SIZE/DUR — and
      # that priority is the point: they are the only cells in this row nobody sees unless they
      # asked for them, so a terminal too narrow for everything keeps what the operator defined
      # and drops the defaults, which are one keystroke away in the detail pane. They are also
      # granted as a PREFIX and never with a gap: the set is read left to right, and a middle
      # column silently missing would make the row lie about which value is which.
      shown_cols, cols_w = mask ? {0, 0} : granted_columns(spare)
      cluster_w += cols_w
      spare -= cols_w
      if show_type = spare >= 7
        cluster_w += 7
        spare -= 7
      end
      if show_size = spare >= 7
        cluster_w += 7
        spare -= 7
      end
      if show_dur = spare >= 6 && (@show_duration || @rank == Store::Rank::Slowest)
        cluster_w += 6
        spare -= 6
      end
      fields = !mask && spare >= 6 ? list_fields : NO_FIELDS
      show_ttfb = !mask && spare >= 7 && (@show_ttfb || @rank == Store::Rank::Ttfb || fields[:ttfb])
      cluster_w += 7 if show_ttfb
      spare -= 7 if show_ttfb
      # CACHE is granted LAST — lowest priority, so it is the FIRST cluster column to drop on a
      # narrow terminal (#1247). It is a specialised signal for web-cache testing, unlike the
      # STA/SRC/TYPE/SIZE/DUR an operator reads on every list, and it is the one built-in whose
      # value is not on the light `FlowRow` — a shown CACHE column costs a head read per visible
      # row (see `cache_status_for`), which a session not doing cache work should not pay. 5
      # cells fit the "CACHE" header and the widest cell ("MISS"); the values are abbreviated.
      # CACHE is an opt-in diagnostic column. Reading it requires one response-head lookup per
      # visible row, so only show it when the bar or active saved view asks a cache: question.
      show_cache = spare >= 6 && fields[:cache]
      cluster_w += 6 if show_cache

      status_x = {rect.right - cluster_w, host_x}.max
      # STA is the one cell here that is not gated on `spare`, so on a pane narrower than the
      # fixed left block plus the cluster it is placed at `host_x` — and three cells from there
      # land ON the frame's hairline and one column past it (a 40-column terminal, the smallest
      # `Layout.usable?` allows, drew `2┃0` over the border and the scroll gauge). `rect` is the
      # framed interior, so it drops like the rest of the cluster instead of spilling: a status
      # code is three cells or none, and two thirds of one is a different code.
      show_status = rect.right - status_x >= 3
      cx = status_x + 4
      src_x = cx
      cx += 6 if show_src
      type_x = cx
      cx += 7 if show_type
      size_x = cx
      cx += 7 if show_size
      dur_x = cx
      cx += 6 if show_dur
      ttfb_x = cx
      cx += 7 if show_ttfb
      cache_x = cx
      cx += 6 if show_cache
      # The custom block sits at the far RIGHT of the cluster, after the built-ins. It is granted
      # before them (above) and drawn after them, and the two orders are independent on purpose:
      # priority decides what survives a narrow terminal, position decides what the eye scans
      # past to reach it — and the built-in cluster is the one an operator reads without looking,
      # so it keeps its place.
      cols_x = cx
      mid = {status_x - host_x, 0}.max
      host_w = {(mid * 2 // 5).clamp(6, 40), mid}.min # never crosses STA even when pinned
      path_x = host_x + host_w + 1
      path_w = {status_x - path_x - 1, 0}.max

      time_heading = @rows_rank ? "TIME" : (newest_first? ? "TIME↓" : "TIME↑")
      screen.text(time_x, hdr_y, time_heading, Theme.muted)
      screen.text(method_x, hdr_y, "METHOD", Theme.muted)
      screen.text(proto_x, hdr_y, "PROTO", Theme.muted)
      screen.text(host_x, hdr_y, "HOST", Theme.muted, width: host_w) if host_w > 0
      screen.text(path_x, hdr_y, "PATH", Theme.muted, width: path_w) if path_w > 0
      screen.text(status_x, hdr_y, "STA", Theme.muted, width: 3) if show_status
      screen.text(src_x, hdr_y, "SRC", Theme.muted, width: 5) if show_src
      screen.text(type_x, hdr_y, "TYPE", Theme.muted, width: 6) if show_type
      screen.text(size_x, hdr_y, "SIZE", Theme.muted, width: 6) if show_size
      screen.text(dur_x, hdr_y, @rows_rank == Store::Rank::Slowest ? "DUR↓" : "DUR", Theme.muted, width: 6) if show_dur
      screen.text(ttfb_x, hdr_y, @rows_rank == Store::Rank::Ttfb ? "TTFB↓" : "TTFB", Theme.muted, width: 6) if show_ttfb
      screen.text(cache_x, hdr_y, "CACHE", Theme.muted, width: 5) if show_cache
      render_columns_header(screen, cols_x, hdr_y, shown_cols)
      Frame.inner_divider(screen, rect, hdr_y + 1, border: Frame.pane_border(focused))

      list_top = hdr_y + 2
      list_h = {rect.bottom - list_top, 0}.max
      @list_last_h = list_h
      ensure_visible(list_h)
      if mask
        # Stop before scroll hints, saved-view messages, column reads and colour
        # rules. No raw value or data-dependent style should reach the screen.
        mask.draw_rows(screen, self, Rect.new(rect.x, list_top, rect.w, list_h), @scroll, focused,
          {time: time_x, short_time: short_time, now: relative_now, method: method_x, proto: proto_x,
           host: host_x, host_w: host_w, path: path_x, path_w: path_w,
           status: (status_x if show_status), src: (src_x if show_src), type: (type_x if show_type),
           size: (size_x if show_size), duration: (dur_x if show_dur)})
        return
      end
      hint_list_scroll(screen, Rect.new(rect.x, list_top, rect.w, list_h))

      if @rows.empty?
        # NOTHING captured yet, and no typed query: the first-run card, whatever else is
        # narrowing. A project opens with a default VIEW on (SavedViews.default_view), so
        # without this the very first thing a new user saw was "no flows match the History +
        # Repeater view" instead of the card telling them where to point their client — and
        # naming the filter that excluded nothing is useless when there was nothing to exclude.
        # A typed query is the one exception: the operator just wrote it and is owed the answer
        # that it matched nothing.
        if awaiting_first_flow?
          list_rect = Rect.new(time_x, list_top, rect.right - time_x, list_h)
          TrafficEmptyState.render(screen, list_rect, variant: :history, listen: listen, capturing: capturing)
          return
        end
        # Mirror Issues/Probe: a recovery hint under the message. The QL-clear
        # cue only applies to a real query (not a Scope-lens-only empty set, which
        # `s` toggles off), so branch on @querying / @query before filtering?.
        # Branch on a real `/` query FIRST (querying-aware hint): a blank-query empty
        # set is caused by the Scope lens or no traffic, where "esc clears the filter"
        # would mislead (`s` clears the lens). Mirrors sitemap_view's ordering.
        msg, hint =
          if @searching_shown
            {"searching", "esc clears the filter"}
          elsif error = @search_error
            {error, "/ to edit the filter"}
          elsif @view_broken
            # FIRST, ahead of the bar: the list is empty because `reload` refused to apply the
            # view, so every other hint here would send the operator to a control that is not
            # the problem.
            {@view_note || "the active view is not a usable query", "v picks another view"}
          elsif !@query.blank?
            # An INVALID query (all terms bad, or a broken regex) reads as "no flows match"
            # unless we say why — @query_note distinguishes it from a genuine empty result, and
            # names the view when a view is also narrowing.
            {@query_note || "no flows match", query_recovery_hint}
          elsif v = active_view
            # A view with a blank bar. Named before the Scope lens for the same reason the bar
            # is: it is the more specific of the two, and "s clears the scope lens" on a
            # view-emptied list points at the wrong control.
            {@view_note || "no flows match the #{v.name} view",
             @hide_static ? "v selects a view · static assets are hidden too" : "v selects a view — All shows everything"}
          elsif @hide_static && @scope.try(&.active?) != true
            # Only the hide-static lens is narrowing, so everything captured so far is an image,
            # a font or a track. Rare, but "no flows" would be a lie about a project that has some.
            {"only static assets so far — they are hidden", "v shows static assets"}
          elsif filtering? # in-scope subset is empty (Scope lens, no QL query)
            {"no flows in scope", @hide_static ? "s clears the scope lens · v shows static assets" : "s clears the scope lens"}
          else
            list_rect = Rect.new(time_x, list_top, rect.right - time_x, list_h)
            TrafficEmptyState.render(screen, list_rect, variant: :history, listen: listen, capturing: capturing)
            return
          end
        # BOTH rows are gated on the room there actually is, on BOTH axes. The hint had the
        # height half; neither had either the other.
        #
        # Vertically: `list_top` is `hdr_y + 2`, so on a pane with a one-row interior (a 40x9
        # terminal — `Layout.usable?`'s floor plus a row) `list_h` is 0 and "no flows match the
        # … view" was painted on the shell's status line, over the key hints.
        #
        # Horizontally: neither call passed a `width`, so `Screen#text` fell back to the whole
        # SCREEN and the 41-character view-empty message ran two columns past the card's right
        # border on a 40-column terminal — the ellipsis landed in the terminal's own margin.
        #
        # Same family as `short_pane_clamp_spec`: clamp one axis, forget the other. Contract:
        # `spec/tui/contract_render_bounds_spec.cr`.
        if list_h > 0
          msg_w = {rect.right - time_x, 0}.max
          screen.text(time_x, list_top, msg, Theme.muted, width: msg_w)
          screen.text(time_x, list_top + 2, hint, Theme.muted, width: msg_w) if list_h > 2
        end
        return
      end

      read_timing = show_ttfb && @rows_rank != Store::Rank::Ttfb
      if read_timing || show_cache || shown_cols > 0
        plan = VisibleColumns.new(read_timing, show_cache, shown_cols, column_heads(shown_cols))
      end
      marker, mixed_rules = prefetch_colors(list_h)
      now = relative_now

      (0...list_h).each do |i|
        ri = @scroll + i
        break if ri >= @rows.size
        if plan && i % COL_CACHE_MAX == 0
          prefetch_fields(ri, {COL_CACHE_MAX, list_h - i, @rows.size - ri}.min, plan)
        end
        row = @rows[ri]
        y = list_top + i
        selected = ri == @selected
        # A marked row (#442) reads as a dim band with a FULLER gutter bar, so it stays
        # distinguishable from the cursor row (which keeps the accent band) and from a
        # cursor row that is ALSO marked (accent band + full bar). Both glyphs are
        # single-width, so no column offset moves — list_top/list_row_at stay valid.
        marked = @marks.marked?(row.id)
        # PROTO is classified here rather than at its own column below, because Colormarker
        # needs it to build the match subject and classifying twice per row per frame is waste.
        kind = list_protocol(row)
        mark = color_for(row, kind, marker, mixed_rules)
        base = if selected
                 focused ? Theme.accent_bg : Theme.selection_dim
               elsif marked
                 Theme.selection_dim
               else
                 Theme.bg
               end
        # A `full` rule MIXES its hue into whatever band the row would already have; it never
        # replaces it. The band is a lightness step (canvas → dim → accent) and the rule is a
        # hue, so the two compose: a selected coloured row keeps the accent band's brightness
        # AND gains the hue, and a marked one keeps the dim band plus its fuller ▌ bar.
        # Replacing the band would make "this is the cursor row" invisible on every coloured
        # row — the one state the operator navigates by.
        bg = (m = mark) && m.style.full? ? Theme.row_tint(Theme.mark_color(m.color), base) : base
        fg = selected || marked ? Theme.text_bright : Theme.text

        # The fill guard covers a TINTED row too, not just a selected/marked one: without it the
        # tint would land only in the cells that pass an explicit bg and the gaps between
        # columns would stay on the canvas — a striped row rather than a band.
        screen.fill(Rect.new(rect.x, y, rect.w, 1), bg) if selected || marked || bg != Theme.bg
        screen.cell(rect.x, y, marked ? '▌' : '▎', Theme.accent, bg) if selected || marked
        # Drawn AFTER the band fill, so on a selected or marked row this one cell overwrites the
        # band and the rule's colour survives at full saturation — which is what makes "selected
        # AND red" read as both rather than as a slightly-tinted cursor row. A '█' on the row's
        # own bg (not a space with a coloured background) composes correctly over a `full` tint
        # and never punches a hole in the selection band.
        if sw > 0 && (m = mark) && m.style.strip?
          screen.cell(strip_x, y, '█', Theme.mark_color(m.color), bg)
        end
        screen.text(time_x, y, fmt_time_memo(row.created_at, short_time, now), Theme.muted, bg)
        # METHOD is a FIXED 8-column cell (method_x .. proto_x), so it needs its own clamp —
        # without a `width:` the limit is the whole SCREEN. RFC 9110 permits any token here and
        # the parser caps nothing, so a long method (`VERSION-CONTROL`, a smuggled
        # `X-CUSTOM-METHOD`) ran straight through PROTO/HOST/PATH.
        #
        # 8, not the 7-in-8 the neighbouring cells use: `PROPFIND` and `CHECKOUT` are exactly 8
        # and both are methods this tool is pointed at (WebDAV, DeltaV), so truncating one to
        # buy a gap would make the clamp itself the regression. The gap comes out of `proto_x`
        # instead (see the geometry above) — a full 8 cannot bleed into PROTO either way, but
        # flush against it `PROPFIND` + `HTTPS` read as the single token `PROPFINDHTTPS`.
        screen.text(method_x, y, row.method, Theme.method_color(row.method), bg, width: 8)
        # PROTO: surface WS/GRPC/SSE (accented so they pop out of the HTTP stream), each
        # carrying the plaintext-vs-TLS signal the HTTP/HTTPS pair has always carried —
        # `Proto::Kind#label` owns that spelling, because a bare WS tag REPLACED the scheme
        # and made a `ws://` row and a `wss://` row byte-identical here. (`kind` is classified
        # at the top of the row, where Colormarker also needs it.)
        # A short-circuited flow says so IN the PROTO column, replacing HTTP/HTTPS (#511).
        # That column already answers "what kind of exchange was this", and for a stub the
        # honest answer is that it was not an exchange at all — gori wrote the response from
        # a rule and no origin was dialed. It has to displace the scheme rather than sit
        # beside it: the row is fixed-width, and a marker that drops off a narrow terminal is
        # a marker that lets someone screenshot a finding the server never took part in. The
        # scheme is still on the row's URL and in the detail pane. Yellow, like #507's
        # `bypass:N` chip — "you are not seeing what you think", not a blocked/failed state.
        proto_label, proto_color = protocol_cell(row, kind)
        px = screen.text(proto_x, y, proto_label, proto_color, bg)
        screen.cell(px + 1, y, '●', Theme.green, bg) if kind.ws? && px + 1 < host_x - 1 && @ws_open.call(row.id)
        screen.text(host_x, y, host_cell(row, host_w), fg, bg, width: host_w) if host_w > 0
        screen.text(path_x, y, origin_path_memo(row), fg, bg, width: path_w) if path_w > 0
        # Failed flows store status 0 — FlowStatus shows the STATE (ERR/ABT) instead of
        # a cryptic "0" indistinguishable from a still-pending "···".
        if show_status
          status, scolor = status_cell(row)
          screen.text(status_x, y, status, scolor, bg, width: 3)
        end
        # SRC: which gori tool produced this flow. `Gori::FlowSource::Kind#label` owns the
        # spelling — the same single-source-of-truth contract `Proto` keeps for PROTO — and
        # `src:` accepts these tags as well as the long tokens, so what is on screen is
        # typeable into the filter bar.
        #
        # NULL (a flow captured before provenance was recorded) draws `—`, not `PROXY`: gori
        # was already writing repeater sends, fuzz hits, crawls and imports into this table
        # before the column existed, so "unknown" is the only honest answer for those rows.
        #
        # Accented for everything except PROXY, which is the norm and stays muted. NOT yellow —
        # `STUB` owns that, and it means "you are not seeing what you think". A Repeater flow
        # IS a real response from the origin; only its request came from gori.
        #
        # An Intercept edit (#1378) takes the cell as `EDIT`, in `STUB`'s yellow and for the same
        # reason: the request on this row is the operator's, not the one the client sent — or the
        # response is, not the one the origin sent.
        if show_src
          src_label, src_color = source_cell(row)
          screen.text(src_x, y, src_label, src_color, bg, width: 5)
        end
        screen.text(type_x, y, fmt_mime_memo(row.content_type), Theme.muted, bg, width: 6) if show_type
        screen.text(size_x, y, fmt_size(row.size), Theme.muted, bg, width: 6) if show_size
        if show_dur
          if HistoryView.open_stream?(row)
            # An event stream still open (#1631): `●` and its events so far, where its
            # duration will land once it closes.
            screen.text(dur_x, y, live_cell(row), Theme.green, bg, width: 6)
          else
            screen.text(dur_x, y, fmt_dur(row.duration_us), Theme.muted, bg, width: 6)
          end
        end
        screen.text(ttfb_x, y, fmt_dur(ttfb_for(row)), Theme.muted, bg, width: 6) if show_ttfb
        # All three optional column groups share the visible-row reads above.
        render_columns_row(screen, cols_x, y, shown_cols, row, fg, bg)
        # CACHE: the normalised cache signal, read from the response head for on-screen rows
        # only (see `cache_status_for`). `none` draws blank, so a list of ordinary traffic is
        # not littered with it and a `HIT` stands out.
        if show_cache
          cache_text, cache_color = cache_cell(cache_status_for(row))
          screen.text(cache_x, y, cache_text, cache_color, bg, width: 5) unless cache_text.empty?
        end
      end
      # The busiest list in gori, and it had no position feedback at all: a 12-row window over
      # 400 flows looked exactly like a 12-row window over 12. `rect` is the framed interior,
      # so `rect.right` is the frame's own hairline — where `scroll_gauge` draws.
      Frame.scroll_gauge(screen, Rect.new(rect.x, list_top, rect.w, list_h),
        @rows.size, @scroll, focused, native_click: true) do |pos|
        select_row(pos.row)
        @scroll = pos.top
      end
    end

    # How many user columns fit in `spare` cells, and what they cost (each width plus its
    # one-column gap). A PREFIX of the set — see the grant note in render_list_rows.
    private def granted_columns(spare : Int32) : {Int32, Int32}
      used = 0
      n = 0
      @columns.columns.each do |c|
        w = Gori::DisplayColumns.width_of(c) + 1
        break if spare - used < w
        used += w
        n += 1
      end
      {n, used}
    end

    private NO_FIELDS = {ttfb: false, cache: false}

    @list_field_key : {String, String?}?
    @list_fields = NO_FIELDS

    # TTFB and CACHE depend on the same parsed fields. Regex terms do not
    # opt in to either column, even when the name matches.
    private def list_fields
      key = {@query, active_view.try(&.query)}
      return @list_fields if @list_field_key == key
      ttfb = cache = false
      key.each do |query|
        next if !query || query.empty?
        QL.fields_used(query).each do |field|
          next if field.regex
          ttfb ||= field.name == "ttfb"
          cache ||= field.name == "cache"
        end
      end
      @list_field_key = key
      @list_fields = {ttfb: ttfb, cache: cache}
    end

    # Each column is granted `width + 1` and DRAWN one cell in, so the spare cell is a LEADING
    # gap rather than a trailing one. Both ends depend on it: the leading gap is what keeps the
    # first column off DUR (whose own cell is granted flush, since it is normally last and a
    # 6-wide duration would otherwise touch), and spending it at the front is what leaves the
    # block ending exactly on the frame's hairline. Charged at the back, the last column's final
    # cell fell off that hairline and the row's right margin moved by one the moment a column was
    # configured.
    private def render_columns_header(screen : Screen, x : Int32, y : Int32, count : Int32) : Nil
      count.times do |i|
        col = @columns.columns[i]
        w = Gori::DisplayColumns.width_of(col)
        # UPPERCASE like every other head here, and clamped to the cell — a label is operator
        # text, so nothing bounds its length but this.
        screen.text(x + 1, y, col.label.upcase, Theme.muted, width: w)
        x += w + 1
      end
    end

    private def render_columns_row(screen : Screen, x : Int32, y : Int32, count : Int32,
                                   row : Store::FlowRow, fg : Color, bg : Color) : Nil
      return if count == 0
      values = @col_values[{row.id, row.created_at, row.state}]? || return
      return if values.size < count
      count.times do |i|
        w = Gori::DisplayColumns.width_of(@columns.columns[i])
        # A miss draws NOTHING — not the selector, not a dash. `—` is already SRC's word for
        # "gori does not know", and a column whose descriptor simply did not match this message
        # is not the same statement.
        screen.text(x + 1, y, values[i], fg, bg, width: w)
        x += w + 1
      end
    end

    # Bottom preview pane: REQUEST | RESPONSE for the selected flow (settings:layout).
    private def render_preview_pane(screen : Screen, rect : Rect, focused : Bool) : Nil
      return if rect.empty? || rect.h < 2
      # Seam between list and preview: must use the same border colour as the enclosing
      # framed card (pane_border(focused)), or ├ / ┤ sit as grey nubs on a gold frame.
      border = Frame.pane_border(focused)
      Frame.inner_divider(screen, rect, rect.y, border: border)
      detail = @preview_detail
      unless detail
        screen.text(rect.x + 1, rect.y + 1, "preview — select a flow", Theme.muted, width: {rect.w - 2, 0}.max)
        return
      end
      ensure_preview_highlight
      body = Rect.new(rect.x, rect.y + 1, rect.w, {rect.h - 1, 0}.max)
      return if body.h < 1
      if body.w >= 60
        half = body.w // 2
        left = Rect.new(body.x, body.y, half, body.h)
        right = Rect.new(body.x + half, body.y, body.w - half, body.h)
        # Vertical hairline between Req and Res; top cell sits on the horizontal seam as ┬.
        screen.cell(body.x + half, rect.y, '┬', border)
        (0...body.h).each { |i| screen.cell(body.x + half, body.y + i, '│', border) }
        render_preview_side(screen, left, "REQUEST", @preview_req_lines, @preview_req_styled,
          @preview_req_styled_cache,
          @preview_scroll_req, pane: :req, active: focused && @preview_focus == :req)
        render_preview_side(screen, right, "RESPONSE", @preview_res_lines, @preview_res_styled,
          @preview_res_styled_cache,
          @preview_scroll_res, pane: :res, active: focused && @preview_focus == :res)
      else
        # Stack Req above Res; reserve one row for a tee-joined mid seam when height allows.
        if body.h >= 3
          half_h = body.h // 2
          mid_y = body.y + half_h
          top = Rect.new(body.x, body.y, body.w, half_h)
          bot = Rect.new(body.x, mid_y + 1, body.w, body.h - half_h - 1)
          Frame.inner_divider(screen, rect, mid_y, border: border)
          render_preview_side(screen, top, "REQUEST", @preview_req_lines, @preview_req_styled,
            @preview_req_styled_cache,
            @preview_scroll_req, pane: :req, active: focused && @preview_focus == :req)
          render_preview_side(screen, bot, "RESPONSE", @preview_res_lines, @preview_res_styled,
            @preview_res_styled_cache,
            @preview_scroll_res, pane: :res, active: focused && @preview_focus == :res) if bot.h > 0
        else
          render_preview_side(screen, body, "REQUEST", @preview_req_lines, @preview_req_styled,
            @preview_req_styled_cache,
            @preview_scroll_req, pane: :req, active: focused && @preview_focus == :req)
        end
      end
    end

    private def render_preview_side(screen : Screen, rect : Rect, title : String,
                                    lines : Array(String)?, styled : Highlight::Windowed?,
                                    styled_cache : Hash(Int32, Highlight::Line), scroll : Int32, *,
                                    pane : Symbol, active : Bool) : Nil
      return if rect.empty?
      bg = active ? Theme.selection_dim : Theme.bg
      screen.fill(rect, bg) if active
      # `▎` in the marker column, not trailing the title — this was the one place in gori
      # where the bar followed its label instead of leading the row. Written on both states so
      # the title sits at the same column either way.
      screen.cell(rect.x, rect.y, active ? '▎' : ' ', Theme.accent, bg)
      screen.text(rect.x + 1, rect.y, " #{title} ", active ? Theme.accent : Theme.muted, bg, attr: Attribute::Bold)
      lines ||= ["(empty)"]
      content_y = rect.y + 1
      content_h = {rect.bottom - content_y, 0}.max
      return if content_h <= 0
      sc = scroll.clamp(0, {lines.size - 1, 0}.max)
      w = {rect.w - 2, 0}.max
      (0...content_h).each do |i|
        li = sc + i
        break if li >= lines.size
        if styled && li < styled.total
          Highlight.draw(screen, rect.x + 1, content_y + i,
            preview_styled_line(styled, li, styled_cache), bg: bg, width: w)
        else
          screen.text(rect.x + 1, content_y + i, lines[li], Theme.text, bg, width: w)
        end
      end
      # Both preview halves scroll independently and neither said so. `rect.right` is the
      # frame's hairline for the stacked layout and the RIGHT half of the split one; for the
      # LEFT half it is the vertical `│` this pane draws between them, which the gauge
      # replaces in place — a vertical rule either way, now one that also says where you are.
      Frame.scroll_gauge(screen, Rect.new(rect.x, content_y, rect.w, content_h),
        lines.size, sc, active, bg) do |pos|
        set_preview_focus(pane)
        if pane == :req
          @preview_scroll_req = pos.top
        else
          @preview_scroll_res = pos.top
        end
      end
    end

    # Heads are already eager in Highlight::Windowed. Cache only body lines, whose tokenizers
    # may otherwise walk the same long JSON/markup line on every terminal refresh.
    private def preview_styled_line(styled : Highlight::Windowed, li : Int32,
                                    cache : Hash(Int32, Highlight::Line)) : Highlight::Line
      return styled.line_at(li) if li < styled.head.size
      if cached = cache[li]?
        return cached
      end
      cache.clear if cache.size >= PREVIEW_STYLED_CACHE_CAP
      cache[li] = styled.line_at(li)
    end

    # Build a bounded message projection for the split list preview. BOTH panes ask for the
    # decoded entity (gzip/deflate/br/zstd + de-chunk), which is what the History DETAIL pane
    # two keystrokes away has always shown for both halves — a gzip'd GraphQL POST is the
    # motivating case in `Gori::Entity`'s own doc comment, and it rendered as garbage here while
    # the response beside it rendered clean. `decode:` stays a parameter rather than becoming
    # unconditional because the byte-faithful reading is the right one for a request DIFF
    # (`Repeater::MessageLines` passes `decode: false` for exactly that reason) and this seam
    # should keep being able to say so. The decoder receives cap+1 as its output ceiling so
    # compression cannot turn this small navigation pane into a multi-MiB allocation; the final
    # slice and marker apply to whichever projection is shown.
    private def preview_text_lines(head : Bytes?, body : Bytes?, *, decode : Bool = false,
                                   wire_size : Int64) : Array(String)
      return ["(empty)"] if head.nil? || head.empty?
      cap = Settings.preview_body_cap
      shown = decode ? Entity.bytes(head, body, cap + 1) : body
      io = IO::Memory.new
      io.write(head)
      if shown && !shown.empty?
        if binary_body?(shown)
          # The same placeholder the DETAIL pane shows, for the same reason: `scrub` below only
          # rewrites INVALID UTF-8, so a VALID multi-byte sequence occurring by chance in binary
          # data survives it and puts a wide/emoji grapheme on screen, which desyncs the
          # terminal's cursor tracking (the 잔상 the placeholder was introduced for). No
          # "press ^X" pointer: hex is a detail-pane mode and this pane has none — the same
          # reason `Repeater::MessageLines` omits it for the Comparer.
          #
          # Sized from the flow's TRUE wire body size, not from `shown`: this pane's bytes are
          # bounded at cap+1, so a 2 MB image would otherwise announce itself as 64 KiB. The
          # head sits right above and still declares whatever encoding was applied.
          io << "— binary body (#{Fmt.size(wire_size)}) — not shown as text —"
        else
          n = {shown.size, cap}.min
          io.write(shown[0, n])
          # `body` is fetched at cap+1, so this also names an encoded input prefix that the Store
          # bounded before decode. `shown` catches the inverse: a small gzip that expands past cap.
          io << "\n… [truncated]" if shown.size > cap || body.try { |b| b.size > cap }
        end
      end
      Utf8.text(io.to_slice).split('\n').map!(&.rstrip('\r'))
    end

    # One clock reading per draw keeps rows in the same second in sync.
    private def relative_now : Int64?
      Time.utc.to_unix if Settings.history_time_format == "relative"
    end

    @last_age : {Int64, Int64, String}?

    def fmt_time_memo(created_at : Int64, short : Bool = false, now : Int64? = relative_now) : String
      # Both layouts stop at seconds, as does LocalTime.at. Floor before
      # the epoch too so a burst shares one formatted timestamp.
      second = created_at // 1_000_000
      if now
        if (last = @last_age) && last[0] == second && last[1] == now
          return last[2]
        end
        # Imported dates outside Time's range still render as a dash.
        t = LocalTime.at(created_at)
        label = t ? Fmt.ago(now - t.to_unix) : "—"
        @last_age = {second, now, label}
        return label
      end
      memo = short ? @short_time_memo : @time_memo
      memo.fetch(second) do
        # Bounded HERE, at the insert: `trim_window` runs only on the unfiltered live append, so
        # a filtered History (a Scope lens alone is one) would otherwise keep a string per flow.
        memo.clear if memo.size >= @max_rows
        memo[second] = LocalTime.format(created_at, short ? "%H:%M:%S" : LocalTime::LIST)
      end
    end

    # Does the full-width TIME leave the row too little for HOST+PATH plus the built-in
    # cluster? Then TIME drops its date. A relative age is short either way.
    private def compact_time?(rect : Rect, sw : Int32) : Bool
      full_host_x = rect.x + 1 + sw + TIME_W + 15 # METHOD (9) + PROTO (6)
      rect.right - full_host_x < HOST_PATH_MIN + BUILTIN_CLUSTER_W
    end

    MIME_MEMO_CAP = 256

    def fmt_mime_memo(ct : String?) : String
      return "—" unless ct
      @mime_memo.fetch(ct) do
        @mime_memo.clear if @mime_memo.size >= MIME_MEMO_CAP
        @mime_memo[ct] = fmt_mime(ct)
      end
    end

    # Classification normalises both MIME types. Consecutive rows often
    # share them, even when the host, path and port all differ.
    @protocol_key : {Int32?, String?, String?, String?}?
    @protocol_kind = Proto::Kind::Http

    private def list_protocol(row : Store::FlowRow) : Proto::Kind
      key = {row.status, row.content_type, row.request_content_type, row.connect_protocol}
      return @protocol_kind if @protocol_key == key
      @protocol_kind = Proto.classify(*key)
      @protocol_key = key
      @protocol_kind
    end

    # Fixed labels and colours shared by the ordinary and masked lists.
    # Never substitute a raw scheme, source reference or rule name here.
    def protocol_cell(row : Store::FlowRow, kind : Proto::Kind = list_protocol(row)) : {String, Color}
      return {"STUB", Theme.yellow} if row.short_circuited?
      {kind.label(row.scheme), kind.http? ? Theme.muted : Theme.accent}
    end

    def source_cell(row : Store::FlowRow) : {String, Color}
      return {"EDIT", Theme.yellow} if row.intercept_edited?
      return {"RULE", Theme.yellow} if row.rewritten?
      src = row.source
      {src.try(&.label) || "—", src.nil? || src.proxy? ? Theme.muted : Theme.accent}
    end

    # Adjacent rows frequently have the same status. Reuse just the
    # last cell, including the theme and the ERR/ABT distinction.
    @last_status : {Int32?, Store::FlowState, UInt32, {String, Color}}?

    private def status_cell(row : Store::FlowRow) : {String, Color}
      if (last = @last_status) && last[0] == row.status && last[1] == row.state && last[2] == Theme.revision
        return last[3]
      end
      cell = FlowStatus.cell(row)
      @last_status = {row.status, row.state, Theme.revision, cell}
      cell
    end

    private HOST_MEMO_CAP = 128
    @fitted_hosts = {} of {String, String, Int32, Int32} => String

    # The HOST cell: the authority, so a non-default port is on the row — `127.0.0.1:19011` and
    # `127.0.0.1:19999` are two services, and a bare `127.0.0.1` made them read identical
    # (#1371). The default port stays elided (`Gori::Url.authority`), so an ordinary row reads
    # as it always did; PROTO already says the scheme.
    #
    # With `width`, fitted by shortening the HOST, never the port: `Screen#text` ellipsizes from
    # the right, which on a long host cut off exactly the `:19011`/`:19999` that tells the two
    # rows apart. (`ProjectPicker.fit_label` is the same rule for the same reason.)
    private def host_cell(row : Store::FlowRow, width : Int32? = nil) : String
      default_port = row.scheme == "https" ? 443 : 80
      return Gori::Url.authority(row.scheme, row.host, row.port) if !width || row.port == default_port
      # A foreign row can hold arbitrarily long strings. Do not keep
      # those alive just for a short display label.
      return fit_authority(row, default_port, width) if row.host.bytesize > 1024 || row.scheme.bytesize > 16
      key = {row.scheme, row.host, row.port, width}
      @fitted_hosts.fetch(key) do
        @fitted_hosts.clear if @fitted_hosts.size >= HOST_MEMO_CAP
        @fitted_hosts[key] = fit_authority(row, default_port, width)
      end
    end

    private def fit_authority(row : Store::FlowRow, default_port : Int32, width : Int32) : String
      full = Gori::Url.authority(row.scheme, row.host, row.port)
      return full if Screen.display_width(full) <= width
      bare = Gori::Url.authority(row.scheme, row.host, default_port)
      port = full.byte_slice(bare.bytesize..)
      room = width - port.size
      room < 2 ? port : "#{Screen.fit(bare, room)}#{port}"
    end

    private def origin_path_memo(row : Store::FlowRow) : String
      return row.target unless Url.absolute_form?(row.target)
      @path_memo.fetch(row.id) do
        @path_memo.clear if @path_memo.size >= @max_rows
        @path_memo[row.id] = Url.origin_path(row.target)
      end
    end

    # Compact flow size (B/KB/MB/GB), bounded to ≤6 cols: request + response bytes, the
    # `size` QL filters on and the CLI and MCP print, so a pending row reads its request
    # bytes. The unit is picked from the ROUNDED magnitude so a value just under a
    # boundary (e.g. 1023.6 KB) rolls up to the next unit ("1.0MB") instead of the
    # misleading "1024KB".
    #
    # Through the memo, like the timestamp and the MIME label beside it: the value is a
    # frozen field of a settled flow, so this is the same String every frame it is drawn.
    # Keyed on the value, so a pending row that settles redraws with its new total.
    # Both History projections share these bounded numeric caches. Neither
    # formatter needs the row or any of its text fields.
    def fmt_size(bytes : Int64?) : String
      return Fmt.size(nil) unless bytes
      @size_memo.fetch(bytes) do
        @size_memo.clear if @size_memo.size >= @max_rows
        @size_memo[bytes] = Fmt.size(bytes)
      end
    end

    # Compact request→response latency (ms/s/m/h), bounded to ≤6 cols. "—" until the
    # response lands; a minute/hour tier keeps very slow flows from overflowing.
    def fmt_dur(us : Int64?) : String
      return Fmt.dur(nil) unless us
      @dur_memo.fetch(us) do
        @dur_memo.clear if @dur_memo.size >= @max_rows
        @dur_memo[us] = Fmt.dur(us)
      end
    end

    # Compact response MIME — the useful subtype (json/html/png/js…), params dropped.
    # "—" until the response lands. Clipped to the column width by the caller.
    private def fmt_mime(ct : String?) : String
      return "—" unless ct
      main = ct.split(';', 2)[0].strip.downcase
      return "—" if main.empty?
      sub = main.includes?('/') ? main.split('/', 2)[1] : main
      case
      when sub.in?("javascript", "x-javascript", "ecmascript") then "js"
      when sub == "x-www-form-urlencoded", sub == "form-data"  then "form"
      when sub == "event-stream"                               then "sse"
      when sub == "octet-stream"                               then "bin"
      when sub == "plain"                                      then "text"
      when sub.ends_with?("+json")                             then "json"
      when sub.ends_with?("+xml")                              then sub == "svg+xml" ? "svg" : "xml"
      else                                                          sub.lchop("vnd.").lchop("x-")
      end
    end

    # Inverts render_detail's chip strip (the one-row `detail_panes` band
    # at rect.y): each chip is " LABEL " (width label.size+2) from rect.x+1 with a
    # 1-col gap between. Returns the pane symbol whose chip is under (mx,my), else nil.
    def detail_pane_at(rect : Rect, mx : Int32, my : Int32) : Symbol?
      return nil if @detail.nil? || my != rect.y
      detail_chip_layout(rect).each do |(pane, x, w)|
        return pane if mx >= x && mx < x + w
      end
      nil
    end

    # Each pane chip's {pane, x, width} — ONE layout for render_detail_chips and the click
    # hit-test. A chip is " LABEL " with a 1-col gap after it. Split, the request-side panes
    # start in the left half and the rest at the right half's edge.
    private def detail_chip_layout(rect : Rect, panes : Array(Symbol) = detail_panes) : Array({Symbol, Int32, Int32})
      chips = Array({Symbol, Int32, Int32}).new(panes.size)
      split = split_detail?(rect)
      lx = split ? rect.x + 2 : rect.x + 1 # split: on each card's top border, past its corner
      # Only the x origin matters. Computing the card height would wrap
      # every note in the footer just to place (or hit-test) the tabs.
      rx = split ? split_divider_x(rect) + 3 : 0
      panes.each do |pane|
        w = detail_pane_label(pane).size + 2
        if split && !SPLIT_LEFT_PANES.includes?(pane)
          chips << {pane, rx, w}
          rx += w + 1
        else
          chips << {pane, lx, w}
          lx += w + 1
        end
      end
      split ? chips : fit_detail_chips(chips, rect)
    end

    # More chips than the row holds (a rewritten flow has five, and at 50 columns they ran
    # past the pane's border): show a window of them that always holds the active pane, so
    # ←/→ still walks every pane and the strip follows. A chip that is not drawn is not in the
    # layout either, so a click cannot land on one.
    # A windowed strip (`fit_detail_chips`) says which way the hidden panes are.
    private def draw_chip_overflow(screen : Screen, rect : Rect, layout : Array({Symbol, Int32, Int32}), panes : Array(Symbol)) : Bool
      return false if layout.empty? || layout.size == panes.size
      screen.text(rect.x, rect.y, "‹", Theme.muted) if layout.first[0] != panes.first?
      screen.text(rect.right - 1, rect.y, "›", Theme.muted) if layout.last[0] != panes.last?
      true
    end

    private def fit_detail_chips(chips : Array({Symbol, Int32, Int32}), rect : Rect) : Array({Symbol, Int32, Int32})
      return chips if chips.empty? || chips.last[1] + chips.last[2] <= rect.right
      active = chips.index { |c| c[0] == @detail_pane } || 0
      limit = rect.right - 2 # the last column is the `›` that says more panes follow
      room = limit - (rect.x + 1)
      first = active
      room -= chips[active][2]
      while first > 0 && (cost = chips[first - 1][2] + 1) <= room
        room -= cost
        first -= 1
      end
      x = rect.x + 1
      shown = [] of {Symbol, Int32, Int32}
      chips.each_with_index do |(pane, _, w), i|
        next if i < first
        break if x + w > limit && i > active
        shown << {pane, x, w}
        x += w + 1
      end
      shown
    end

    # Compact mode word shown before the toggle chips (and asserted by specs).
    private def detail_mode_status(hex : Bool, ws : Bool, dv : DetailView) : String
      return "HEX" if hex
      return "RAW" if ws
      # Checked before `binary`: a gRPC pane is both, and what the operator needs named is
      # which reading of each message payload is on screen.
      return dv.pretty ? (dv.grpc_json ? "JSON" : "PROTOBUF") : "BYTES" if dv.grpc
      return "BINARY" if dv.binary
      dv.pretty ? "PRETTY" : "RAW"
    end

    # Is reveal-whitespace actually SHOWING? The global `b` toggle is not the whole answer: hex
    # and a binary placeholder both displace it, and on a synthetic log pane `reveal_lines`
    # answers nil because there are no raw bytes behind the pane at all. Asked in one place
    # because `render_detail` paints from it and `detail_mode_at` hit-tests from it, and a chip
    # strip that disagrees with the body is the defect this pane already had: `b` on MESSAGES
    # relabelled the strip RAW and lit ` b:raw ` over a body it had not touched.
    private def reveal_active?(hex : Bool, dv : DetailView) : Bool
      @reveal && !hex && !dv.binary && !log_pane?
    end

    def render_detail(screen : Screen, rect : Rect, focused : Bool = true, strip_focused : Bool = false,
                      step_meta : String? = nil) : Nil
      return if rect.empty?
      detail = @detail
      unless detail
        screen.text(rect.x + 1, rect.y, "no flow selected", Theme.muted)
        return
      end
      # Back-to-list breadcrumb on the top border: which list, which row of it, and what is
      # open. See Frame::Crumb — the `‹` is a button, hit-tested off the same rect.
      if c = detail_crumb
        Frame.crumb(screen, rect, c, meta: step_meta)
      end
      # Pane strip: show ALL panes as chips with the active one highlighted, so it's
      # obvious there's more behind (←/→ walk `detail_panes`, in that order).
      @split_room = rect.w >= DETAIL_SPLIT_MIN_W
      hex = detail_hex?(detail)
      dv = detail_view
      ws = reveal_active?(hex, dv)
      mode = detail_mode_status(hex, ws, dv)
      mode = "#{mode}   REFLECTED" if reflect_marks
      body = split_detail?(rect) ? render_split(screen, rect, focused, strip_focused, mode) : render_detail_chrome(screen, rect, focused, strip_focused, mode)
      if hex && (bytes = detail_pane_bytes)
        render_detail_hex(screen, body, bytes, focused)
        return
      end
      if ws && (rl = reveal_lines)
        render_reveal(screen, body, rl, focused: focused)
        return
      end

      render_detail_body(screen, body, focused: focused)
      render_reflect_readout(screen, rect, focused) if Settings.show_reflected?
    end

    private def render_detail_hex(screen : Screen, body : Rect, bytes : Bytes, focused : Bool) : Nil
      @detail_last_h = body.h # the page step (detail_page_rows) reads it in hex too
      cols = HexView.cols(body.w)
      @detail_scroll = @detail_scroll * @detail_hex_cols // cols # a resize keeps the same bytes on top
      if (top = @drawn_hex_top) && @detail_hex_cols == cols
        screen.hint_scroll(body, @detail_scroll - top)
      end
      @drawn_hex_top = @detail_scroll
      @detail_hex_cols = cols
      HexView.render(screen, body, bytes, @detail_scroll)
      Frame.scroll_gauge(screen, body, HexView.rows(bytes.size, cols), @detail_scroll, focused) { |pos| @detail_scroll = pos.top }
    end

    # The unsplit chrome: the pane strip, the mode word, the rule under them and the footer.
    # Returns the text rect.
    private def render_detail_chrome(screen : Screen, rect : Rect, focused : Bool, strip_focused : Bool,
                                     mode : String) : Rect
      x, windowed = render_detail_chips(screen, rect, strip_focused)
      # A windowed strip has no room for the mode word, and one drawn there read as one more
      # chip (`REQUEST RESPONSE ORIGINAL PRETTY`) and sat on the `›` that says panes follow.
      mode = "" if windowed
      # The status word (PRETTY / RAW / HEX / BINARY …) and nothing else: the strip used to
      # carry a keyed chip per toggle plus a nav crib (`^X:hex  b:ws  p:pretty · ↑/↓←/→ · ⇧sel
      # · y · space · esc`), eleven tokens beside three pane tabs. The strip names the panes and
      # the reading on screen; the keys are the footer's (`HistoryController#body_hint`).
      # Bounded by the pane's right border (`rect.right`): a draw with no `width:` ran over the
      # `│` on a sub-110-column pane (#1376).
      draw_detail_hint(screen, x + 1, rect, mode)
      Frame.inner_divider(screen, rect, rect.y + 1, border: Frame.pane_border(focused))
      # The text rect and the footer strip under it come from ONE derivation
      # (`detail_text_rect`), shared with the controller's click/drag hit-test.
      lines = detail_footer_fit(rect)
      body = full_text_rect(rect, lines.size) || Rect.new(rect.x + 1, rect.y + 2, {rect.w - 2, 0}.max, 0)
      render_detail_footer(screen, rect, body, focused, lines)
      body
    end

    # The fewest text rows the body keeps when the footer strip competes for height. Below
    # this the footer is dropped whole rather than squeezing the pane to a sliver: the bytes
    # are what the drill-in is FOR, the strip is what gori says about them.
    DETAIL_FOOTER_MIN_BODY = 3

    # The detail drill-in's TEXT rect inside the framed interior `inner`: under the pane
    # strip + mode row, above the footer strip. nil when the terminal is too short to leave
    # any text rows. ONE derivation for the render and for the controller's click/drag/
    # double-click hit-test — a body drawn against one rect and hit-tested against another
    # is a dead row, which is exactly what a footer added on the render side alone would
    # have made of the last lines of the pane.
    def detail_text_rect(inner : Rect) : Rect?
      return card_text(split_focus_cards(inner)[0]) if split_detail?(inner)
      full_text_rect(inner)
    end

    # Unsplit, the footer also needs a divider. Use the same fitted rows
    # for layout and paint. Hit tests measure afresh for their own rect.
    private def full_text_rect(inner : Rect, footer_rows : Int32 = detail_footer_fit(inner).size) : Rect?
      top = inner.y + 2 # pane strip + mode row
      h = inner.bottom - top
      return nil if h <= 0
      h -= footer_rows + 1 if footer_rows > 0
      Rect.new(inner.x + 1, top, {inner.w - 2, 0}.max, h)
    end

    # The footer strip: a divider, then gori's own sentences about the flow (provenance,
    # advisories) one per row, when there are any; the exchange's facts are on the border. Drawn under the text of EVERY pane —
    # request, response, hex, frames, messages — because none of it is a property of the
    # pane: status, sizes and latency describe the exchange, and the provenance note says
    # where the request came from. It used to ride the REQUEST pane's trailer, spliced
    # after the wire bytes as if it were part of the message (P7: the panes are the wire's
    # bytes, and a reader copying the pane got gori's sentence with them).
    private def render_detail_footer(screen : Screen, inner : Rect, body : Rect, focused : Bool,
                                     lines : Array(Highlight::Line)) : Nil
      render_detail_stats(screen, inner)
      return if lines.empty?
      y = body.bottom
      Frame.inner_divider(screen, inner, y, border: Frame.pane_border(focused))
      lines.each_with_index do |line, i|
        Highlight.draw(screen, body.x, y + 1 + i, line, width: body.w)
      end
    end

    # Status, protocol, sizes, latency, type and time, on the pane's BOTTOM border (the row
    # under `inner`, the shell's frame), padded like every other border label. They used to
    # take a divider and a row at the foot of every detail for facts that describe the
    # exchange, not the pane; the border was carrying nothing.
    private def render_detail_stats(screen : Screen, inner : Rect) : Nil
      detail = @detail || return
      return if inner.w < 12
      Highlight.draw(screen, inner.x + 1, inner.bottom, detail_stats_line(detail, padded: true), width: inner.w - 2)
    end

    # The footer's rows, top to bottom. Built per call rather than memoised: a handful of
    # short strings, and a live flow's facts change under the pane (pending → complete) via
    # `refresh_detail`, which does not go through the view cache.
    # The footer's lines as the ROWS they take at `width`. Each line was one clipped row, so
    # the sentence naming the rules that rewrote a flow lost the rule names at 132 columns,
    # with no other place to read them. A line gori wrote in one colour wraps instead, to
    # `cap` rows at most so one long sentence cannot take the pane from the bytes; a sentence
    # cut at the cap ends in ` …`, so a list of rule names never reads as complete when it
    # is not. `cap` 1 is the old single row, clipped by the draw.
    private def detail_footer_rows(lines : Array(Highlight::Line), width : Int32, cap : Int32) : Array(Highlight::Line)
      return lines if cap == 1
      width = {width, 1}.max
      lines.flat_map do |line|
        span = line[0]?
        next [line] unless span && line.size == 1 && Screen.display_width(span.text) > width
        rows = NoteDetailOverlay.wrap_text(span.text, width)
        if rows.size > cap
          rows = rows.first(cap)
          rows[-1] = "#{rows[-1][0, Screen.column_for(rows[-1], {width - 2, 0}.max)]} …"
        end
        rows.map { |text| [Highlight::Span.new(text, span.fg, span.attr)] }
      end
    end

    DETAIL_FOOTER_WRAP = 3

    # The rows the footer is drawn with in `inner`: as many wrap rows as leave the body its
    # DETAIL_FOOTER_MIN_BODY, down to one clipped row per line, and none
    # only when even that does not fit. ONE answer for the height and for both renders.
    private def detail_footer_fit(inner : Rect) : Array(Highlight::Line)
      budget = inner.h - 2 - 1 - DETAIL_FOOTER_MIN_BODY # two header rows and a divider
      return EMPTY_LINES if budget <= 0
      lines = detail_footer_lines
      return EMPTY_LINES if lines.empty? || lines.size > budget
      DETAIL_FOOTER_WRAP.downto(1) do |cap|
        rows = detail_footer_rows(lines, inner.w - 2, cap)
        return rows if rows.size <= budget
      end
      EMPTY_LINES
    end

    private def detail_footer_lines : Array(Highlight::Line)
      detail = @detail
      return EMPTY_LINES unless detail
      # The exchange's own facts are not here: they ride the pane's bottom border
      # (`render_detail_stats`), so the common flow with nothing else to say has no strip.
      lines = [] of Highlight::Line
      if summary = @detail_rpc_summary
        lines << [Highlight::Span.new(summary[0], summary[1] ? Theme.red : Theme.accent)]
      end
      # Down here rather than on the MESSAGES chip: a label that ticks would move every chip
      # to its right (see `detail_pane_label`).
      if @ws_open.call(detail.row.id)
        open = Fmt.ago((Time.utc.to_unix_ms * 1000 - detail.row.created_at) // 1_000_000)
        lines << [Highlight::Span.new("● open #{open}", Theme.green),
                  Highlight::Span.new(Hotkeys.expand_menu_paths(@registry,
                    " · {space:detail.inject-frame} injects a frame into the socket"), Theme.muted)]
      end
      # Where this request came from, spelled out — the SRC column has five cells and has to
      # abbreviate. Only when gori itself produced it: a proxy capture is the norm and needs
      # no sentence, and a pre-provenance row has nothing true to say (the column's `—` is the
      # whole answer). Muted, not yellow: this is a fact about the flow, not a warning.
      if note = source_note(detail.row)
        lines << [Highlight::Span.new(note, Theme.muted)]
      end
      # An Intercept edit (#1378): REQUEST is what went upstream (RESPONSE what the client got),
      # and its peer's own message is one pane over. Yellow, like the row's `EDIT` cell.
      if note = intercept_edit_note(detail.row)
        lines << [Highlight::Span.new(note, Theme.yellow)]
      end
      if note = @detail_rewrite_note
        lines << [Highlight::Span.new(note, Theme.yellow)]
      end
      # Interim 1xx responses ahead of the final one: a fact about the exchange, not a warning.
      if interims = @detail_interims
        n = interims.heads.size + interims.omitted
        lines << [Highlight::Span.new(
          "the origin sent #{n} interim 1xx response#{n == 1 ? "" : "s"} before this one — see INTERIM", Theme.muted)]
      end
      # What gori has to say about this exchange that its bytes cannot (`FlowRow#advisory`).
      detail.row.each_advisory do |a|
        lines << [Highlight::Span.new("! #{a}", Theme.yellow)]
      end
      lines
    end

    # Which side the operator edited at Intercept and where its original is, or nil for a flow
    # nobody edited there.
    private def intercept_edit_note(row : Store::FlowRow) : String?
      request, response = row.intercept_edited_request?, row.intercept_edited_response?
      if request && response
        "! edited at Intercept — the client's original request is in ORIGINAL, the origin's response in ORIGINAL RESP"
      elsif request
        "! edited at Intercept — the client's original request is in ORIGINAL"
      elsif response
        "! response edited at Intercept — the origin's original response is in ORIGINAL RESP"
      end
    end

    # `200 · HTTP/1.1 · req 312B · res 1.4KB · 123ms · application/json · 09-05 14:02:11` —
    # the row's cells, spelled out where the list had to abbreviate. Sizes are WIRE sizes
    # (head + true body size, not the capture-capped blob), and the SIZE column is their sum;
    # latency and `res` read `—` until the response lands, like the list's DUR. The status
    # cell is `FlowStatus.cell` so ERR/ABT here can never disagree with the list.
    private def detail_stats_line(detail : Store::FlowDetail, *, padded : Bool = false) : Highlight::Line
      row = detail.row
      sep = Highlight::Span.new(" · ", Theme.muted)
      status, scolor = status_cell(row)
      line = Highlight::Line.new(21) # all fields, separators and the two border spaces
      pad = Highlight::Span.new(" ", Theme.muted)
      line << pad if padded
      line << Highlight::Span.new(status, scolor, Attribute::Bold)
      line << sep << Highlight::Span.new(row.short_circuited? ? "STUB" : detail.http_version,
        row.short_circuited? ? Theme.yellow : Theme.text_bright)
      req = detail.request_head.size.to_i64 + detail.request_wire_body_size
      line << sep << Highlight::Span.new("req ", Theme.muted) << Highlight::Span.new(fmt_size(req), Theme.text_bright)
      line << sep << Highlight::Span.new("res ", Theme.muted) << Highlight::Span.new(fmt_size(row.response_size), Theme.text_bright)
      line << sep << Highlight::Span.new(fmt_dur(row.duration_us), Theme.text_bright)
      line << sep << Highlight::Span.new("TTFB #{fmt_dur(row.ttfb_us)}", Theme.text_bright) if row.ttfb_us
      if (ct = row.content_type) && !(essence = ct.split(';', 2)[0].strip).empty?
        line << sep << Highlight::Span.new(essence, Theme.muted)
      end
      line << sep << Highlight::Span.new(fmt_time_memo(row.created_at), Theme.muted)
      if @detail_frozen > 0
        # The same colour the Issues detail badges a FROZEN row with, so the two read as one
        # fact. `×N` because an issue can hold several copies of one flow (before and after
        # a retest), and "frozen" alone would undersell the second.
        line << sep << Highlight::Span.new("frozen ×#{@detail_frozen}", Theme.syn_header)
      end
      line << pad if padded
      line
    end

    # Re-count after a freeze made FROM this detail (#1038), so the marker appears without
    # closing and re-opening the flow. A no-op with no detail open.
    def refresh_evidence_marker(store : Store) : Nil
      d = @detail || return
      @detail_frozen = store.evidence_count_for(Store::LinkRefKind::Flow, d.row.id)
    end

    # "sent by gori — repeater (tui), session #42", or nil for a proxy capture and for a row
    # whose provenance predates the columns. `Gori::FlowSource` owns both spellings.
    private def source_note(row : Store::FlowRow) : String?
      # A short-circuited proxy flow names the rule that answered it (#1237): `STUB` says gori
      # answered, this says with what — and it stays true after that rule is edited or deleted.
      if row.short_circuited? && (ref = row.source_ref) && !ref.empty?
        return "answered by gori — #{ref}"
      end
      src = row.source
      if src.nil? || src.proxy?
        # A proxy capture says nothing here unless its client named itself (`Gori::ClientTag`),
        # and then it says which one — the `client:` value, so it can be typed into the bar.
        return row.client_tag.try { |t| "captured from client #{t}" }
      end
      via = row.source_surface.try { |sf| " (#{sf.token})" } || ""
      # `#3` for a numeric session id, the string itself for anything else — an import's ref is
      # the FILE it was read out of, and `#partner.har` would read as an id it is not. The
      # column is opaque by design (each tool numbers its own space, some not at all), so this
      # is the one place that has to guess, and it guesses only about punctuation.
      ref = row.source_ref.try { |r| !r.empty? && r.each_char.all?(&.ascii_number?) ? " ##{r}" : " · #{r}" } || ""
      verb = src.sent_by_gori? ? "sent by gori" : "read in by gori"
      "#{verb} — #{src.token}#{via}#{ref}"
    end

    # Draws the pane chip strip and returns the x column just past the last chip. The
    # active chip is a gold pill when the strip holds focus (same "gold = focus is here"
    # cue as the sub-tab strips one level up), else the accent pill; body-focused keeps
    # today's look.
    # One muted run of the detail header row, clipped (ellipsized) at the pane's right border.
    # Returns the x past what was drawn, or `x` when no cell was free.
    private def draw_detail_hint(screen : Screen, x : Int32, rect : Rect, text : String) : Int32
      room = rect.right - x
      return x if room <= 0
      screen.text(x, rect.y, text, Theme.muted, width: room)
    end

    # Split, the companion's chip wears the at-rest band (it is on screen, not focused), and
    # the returned x — where the mode word goes — is past the FOCUSED half's last chip.
    private def render_detail_chips(screen : Screen, rect : Rect, strip_focused : Bool) : {Int32, Bool}
      companion = split_detail?(rect) ? split_companion_pane : nil
      focus_left = split_focus_left?
      end_x = rect.x + 1
      panes = detail_panes
      layout = detail_chip_layout(rect, panes)
      windowed = draw_chip_overflow(screen, rect, layout, panes)
      layout.each do |(pane, cx, _)|
        active = pane == @detail_pane
        shown = active || pane == companion
        fg = active && strip_focused ? Theme.ink_on(Theme.focus_gold) : (shown ? Theme.text_bright : Theme.muted)
        bg = active && strip_focused ? Theme.focus_gold : (shown ? Theme.accent_bg : Theme.bg)
        x = screen.text(cx, rect.y, " #{detail_pane_label(pane)} ", fg, bg,
          attr: active ? Attribute::Bold : Attribute::None, width: {rect.right - cx, 0}.max) + 1
        same_side = companion.nil? || SPLIT_LEFT_PANES.includes?(pane) == focus_left
        end_x = x if same_side
      end
      {end_x, windowed}
    end

    # Input can move several times between draws. Compare with the last
    # painted rows, independently of the map used by clicks and wheels.
    @drawn_rows : Array(Wrap::Row)?
    @drawn_hex_top : Int32?

    private def hint_detail_scroll(screen : Screen, body : Rect, rows : Array(Wrap::Row)) : Nil
      old, @drawn_rows = @drawn_rows, rows
      return unless old && !old.empty? && !rows.empty? && old.first != rows.first
      if down = old.index(rows.first)
        screen.hint_scroll(body, down)
      elsif up = rows.index(old.first)
        screen.hint_scroll(body, -up)
      end
    end

    # Keep only short visual slices. A long unwrapped row could otherwise
    # pin an entire body. Width is significant for clipped whitespace marks.
    @detail_slices : Hash({Wrap::Row, Int32}, Highlight::Line)?

    private def detail_slice(vr : Wrap::Row, width : Int32 = 0, & : -> Highlight::Line) : Highlight::Line
      return yield if vr.b - vr.a > 512
      slices = @detail_slices ||= {} of {Wrap::Row, Int32} => Highlight::Line
      key = {vr, width}
      if hit = slices[key]?
        return hit
      end
      slices.clear if slices.size >= 128
      slices[key] = yield
    end

    @detail_span_index : Highlight::SpanIndex?

    private def wrapped_line(styled : Highlight::Line, vr : Wrap::Row) : Highlight::Line
      if vr.a > 0 && styled.size >= 64
        index = @detail_span_index
        unless index && index.line.same?(styled)
          index = @detail_span_index = Highlight::SpanIndex.new(styled)
        end
      end
      Highlight.slice_chars(styled, vr.a, vr.b, index: index)
    end

    # The normal (non-hex, non-reveal) detail body: request/response/decoded-pane text,
    # windowed + soft-wrapped. Split out of render_detail to keep that dispatch's
    # cyclomatic complexity under ameba's threshold.
    # Steady-scroll hot path: only materialises/styles VISIBLE lines — never the full
    # multi-MiB body. Full plain-line materialisation is left to the caret and search
    # helpers outside the every-frame loop.
    private def render_detail_body(screen : Screen, body : Rect, focused : Bool = true) : Nil
      dv = detail_view
      total = dv.total
      @detail_last_h = body.h
      gw = Settings.show_gutter ? {Gutter.width(total), body.w}.min : 0
      cw = {body.w - gw, 0}.max
      detail_record_metrics(gw, cw)
      return if cw <= 0
      ensure_detail_visible(body.h) if detail_navigable? && focused
      selecting = focused && detail_navigable? && @detail_read.selection?
      # The wrap is computed on the PLAIN text (`line_text`) and the styled overlay is then
      # sliced to the same char range — Highlight is a 1:1 colour overlay, so one layout
      # describes both and the colours cannot land a column off the glyphs.
      line_at = ->(i : Int32) { detail_line_text(dv, i) }
      rows = detail_rows(cw, body.h, total, line_at)
      hint_detail_scroll(screen, body, rows)
      xs = detail_xscroll
      wrapped = detail_wrap?
      marks = reflect_marks
      # The search band scans the whole logical line, and under wrap one minified body line
      # can fill the viewport — so the scan is kept per pane across rows and frames
      # (`Wrap::SearchMemo`), not redone per drawn row.
      searching = !@search_hl.empty?
      rows.each_with_index do |vr, i|
        li = vr.li
        y = body.y + i
        draw_detail_gutter(screen, body.x, y, gw, vr, focused)
        styled = styled_detail_line(dv, li)
        row = wrapped ? detail_slice(vr) { wrapped_line(styled, vr) } : styled
        Highlight.draw(screen, body.x + gw, y, row, width: cw, start_col: xs)
        marks.try { |m| m.paint(screen, body.x + gw, y, row, li, vr.a, vr.b, cw, xs) { detail_line_text(dv, li) } }
        need_plain = (focused && detail_navigable? && (li == @detail_read.cy || selecting)) || searching
        plain = need_plain ? detail_line_text(dv, li) : nil
        paint_detail_line_chrome(screen, body.x + gw, y, li, plain, focused, total, vr.a, vr.b) if plain
        # The plain-text line feeds ONLY the search overlay, so skip it when no query is
        # active (else every frame builds/scans discarded strings per row).
        if (text = plain) && searching
          Wrap.mark_search(screen, body.x + gw, y, text, vr.a, vr.b, @search_hl, body.x + gw + cw, xoff: xs, memo: search_scan(li, text))
        end
      end
      draw_detail_gauge(screen, body, total, cw, line_at, focused)
    end

    # The detail body scrolls (`@detail_scroll`) and had no gauge, while the Repeater's
    # structurally identical response pane has had one all along. `total` is LINES, and
    # `detail_rows` windows by wrapped ROWS, so the two disagree on a wrapped line — the
    # gauge is a proportion, and lines are the number the operator's ↑/↓ and the gutter
    # both count in, which makes it the honest one to show. Except when the lines FIT and
    # only the wrap overflows: there is no line proportion then, and no gauge would say the
    # pane does not scroll. That case counts wrapped rows, over at most `body.h` lines.
    private def draw_detail_gauge(screen : Screen, body : Rect, total : Int32, cw : Int32,
                                  line_at : Int32 -> String, focused : Bool) : Nil
      unless total <= body.h && detail_wrap?
        return Frame.scroll_gauge(screen, body, total, @detail_scroll, focused) do |pos|
          @detail_scroll, @detail_scroll_sub = if detail_wrap? && cw > 0
                                                 Wrap.scroll_anchor(pos.top, total, body.h, detail_layout_fn(cw, line_at))
                                               else
                                                 {pos.top, 0}
                                               end
          @detail_read.scroll_without_selecting { detail_scroll_view(0) }
        end
      end
      lay = detail_layout_fn(cw, line_at)
      rows = (0...total).sum { |i| lay.call(i).rows }
      top = (0...@detail_scroll).sum { |i| lay.call(i).rows } + @detail_scroll_sub
      Frame.scroll_gauge(screen, body, rows, top, focused) do |pos|
        # Absolute visual offset, even for several motion events per frame.
        remaining = pos.top
        total.times do |i|
          height = lay.call(i).rows
          if remaining < height
            @detail_scroll, @detail_scroll_sub = i, remaining
            break
          end
          remaining -= height
        end
        @detail_read.scroll_without_selecting { detail_scroll_view(0) }
      end
    end

    # Windowed render of revealed (whitespace-visible) lines — mirrors the normal
    # detail body loop but styles each visible line via Reveal.
    private def render_reveal(screen : Screen, body : Rect, lines : Array(String), focused : Bool = true) : Nil
      total = lines.size
      @detail_last_h = body.h
      gw = Settings.show_gutter ? {Gutter.width(total), body.w}.min : 0
      cw = {body.w - gw, 0}.max
      detail_record_metrics(gw, cw)
      return if cw <= 0
      ensure_detail_visible(body.h) if detail_navigable? && focused
      # Reveal substitutes a 1-column marker for every control char (tab → '→', CR → '␍'),
      # which is exactly what `Screen.grapheme_cols` already scores them, so the wrap of the
      # RAW line and the wrap of the revealed line are the same break — no second layout.
      line_at = ->(i : Int32) { lines[i] }
      rows = detail_rows(cw, body.h, total, line_at)
      hint_detail_scroll(screen, body, rows)
      xs = detail_xscroll
      searching = !@search_hl.empty?
      rows.each_with_index do |vr, i|
        y = body.y + i
        line = lines[vr.li]
        draw_detail_gutter(screen, body.x, y, gw, vr, focused)
        # `last` only on the row that actually ends the line — the ␊ marker belongs at the
        # true end of the line, not at every wrap break inside it.
        eol = vr.b >= line.size && vr.li < total - 1
        styled = detail_slice(vr, cw + xs) do
          text = vr.a == 0 && vr.b == line.size ? line : line[vr.a...vr.b]
          Reveal.styled(text, eol, cw + xs)
        end
        Highlight.draw(screen, body.x + gw, y, styled, width: cw, start_col: xs)
        paint_detail_line_chrome(screen, body.x + gw, y, vr.li, line, focused, total, vr.a, vr.b,
          reveal: true)
        next unless searching
        Wrap.mark_search(screen, body.x + gw, y, line, vr.a, vr.b, @search_hl, body.x + gw + cw,
          xoff: xs, memo: search_scan(vr.li, line), reveal: true)
      end
      draw_detail_gauge(screen, body, total, cw, line_at, focused)
    end

    # Detail-pane gutter: the line number rides the FIRST visual row of a logical line only
    # (Burp style); a continuation gets a blank of the same width so the text column stays
    # put and no stale digits survive there.
    private def draw_detail_gutter(screen : Screen, x : Int32, y : Int32, gw : Int32,
                                   vr : Wrap::Row, focused : Bool) : Nil
      return if gw <= 0
      if vr.sub == 0
        Gutter.draw(screen, x, y, vr.li, gw, current: focused && vr.li == @detail_read.cy)
      else
        screen.text(x, y, " " * {gw - 1, 0}.max, Theme.muted, width: gw)
      end
    end

    # Selection tint + block caret for ONE drawn row. `rs`/`re` bound the row's slice of the
    # line (the whole line when nothing wrapped), so a selection spanning a wrap break is
    # painted on each row it covers and the caret paints on exactly one of them — the row
    # that STARTS at its column, matching Wrap::Layout#row_of.
    #
    # `@detail_xscroll` shifts both left (0 under wrap) and the caret is dropped when that puts
    # it outside the visible content: it addresses a column the base draw did not paint, and a
    # block caret over the gutter — or over the pane next door — is a lie about where it is.
    private def paint_detail_line_chrome(screen : Screen, x : Int32, y : Int32, li : Int32,
                                         line : String, focused : Bool, total : Int32,
                                         rs : Int32 = 0, re : Int32 = -1,
                                         *, reveal : Bool = false) : Nil
      return unless focused && detail_navigable?
      re = line.size if re < 0
      cw = @detail_last_cw
      # Resolved for this row alone: a selection down a long body is mostly lines not on screen.
      if span = @detail_read.highlight_span(li, line.size, total)
        a = {span[0], rs}.max
        b = {span[1], re}.min
        paint_char_span_bg(screen, x, y, line, a, b, Theme.accent_bg, rs, cw, reveal: reveal) if a < b
      end
      return unless li == @detail_read.cy
      cx = @detail_read.cx.clamp(0, line.size)
      return unless cx >= rs && (cx < re || re >= line.size)
      px = x + Wrap.row_col(line, nil, rs, cx, reveal: reveal) - detail_xscroll
      # Clipped only while the pane is PANNED. With no offset the caret is inside the row by
      # construction, save for one case: an end-of-line caret on a row exactly as wide as the
      # pane sits at x + cw, which is the border cell. That is where this pane (and every
      # other one in the tree) has always drawn it, so clipping it unconditionally would trade
      # a caret one column too far right for no caret at all.
      return if detail_xscroll > 0 && (px < x || (cw > 0 && px >= x + cw))
      ch = cx < line.size ? Screen.caret_glyph(line, cx) : ' '
      shown = reveal ? (Reveal.visible_grapheme(ch.to_s) || ch) : ch
      screen.cell(px, y, shown, Theme.bg, Theme.accent_bg)
      screen.cursor(px, y)
    end

    # `row_start` is the char index the drawn row begins at — 0 for an unwrapped line, the
    # wrap break for a continuation row. Columns are measured from THERE, so a tint on a
    # continuation row starts at the pane's left edge like the text it covers.
    # `cw` is the visible content width, used only to clip a tint that the h-scroll offset
    # pushed outside the pane (0 ⇒ no clip, which is what every wrapped row wants: it cannot
    # exceed the width it was laid out at).
    private def paint_char_span_bg(screen : Screen, x : Int32, y : Int32, line : String,
                                   x0 : Int32, x1 : Int32, bg : Color, row_start : Int32 = 0,
                                   cw : Int32 = 0, *, reveal : Bool = false) : Nil
      return if x0 >= x1
      # Cluster-wise, matching the base draw and the caret. Summing draw_width over single
      # CHARS is exactly the retired per-codepoint measure: it drifts right by each
      # cluster's inflation (1 column for a skin tone, 9 for a ZWJ family), and drawing
      # char-by-char also SHREDS a cluster across cells, stranding a bare combining mark in
      # one of its own. Span edges snap outward so the tint covers whole glyphs.
      a = {Screen.cluster_start(line, {x0, line.size}.min), row_start}.max
      b = Screen.cluster_end(line, {x1, line.size}.min)
      return if a >= b
      px = x + Wrap.row_col(line, nil, row_start, a, reveal: reveal) - detail_xscroll
      # One forward walk (`Wrap.each_cluster`), stopped at the last cell anything can be
      # drawn in: re-deriving each cluster's edge and slice by char index re-walked the line
      # per cluster, and an unwrapped selected line has no other bound. A selected minified
      # body with one `é` cost seconds per frame.
      right = detail_xscroll > 0 && cw > 0 ? {x + cw, screen.width}.min : screen.width
      Wrap.each_cluster(line, a, b) do |seg|
        break if px >= right
        w = Wrap.draw_width(seg, reveal)
        # Clipped only while panned — see `paint_detail_line_chrome`. A wrapped row cannot
        # exceed the width it was laid out at, so the unpanned draw is byte-identical.
        shown = reveal ? Reveal.rendered_text(seg) : seg
        screen.text(px, y, shown, Theme.text, bg) if detail_xscroll <= 0 || (px >= x && (cw <= 0 || px + w <= x + cw))
        px += w
      end
    end

    # Caret moves and list updates need the same syntax colours. Keep one
    # ordinary query, not an arbitrarily large pasted colour array.
    @query_style_key : {String, Bool, UInt32}?
    @query_colors : Array(Color)?

    private def query_colors : Array(Color)
      key = {@query, @querying, Theme.revision}
      if @query_style_key == key && (cached = @query_colors)
        return cached
      end
      base = @querying ? Theme.text_bright : Theme.text
      colors = Highlight.filter_query(@query, base, known: QL_KNOWN, shaped: QL::FIELD_SHAPED)
      if colors.size <= 4096
        @query_style_key = key
        @query_colors = colors
      end
      colors
    end

    private def render_ql_bar(screen : Screen, rect : Rect) : Nil
      state = @searching_shown ? "searching — showing previous results" : @search_error
      if @querying
        state_width = state ? {Screen.draw_width(state) + 2, rect.w // 2}.min : 0
        screen.text(rect.right - state_width, rect.y, state, Theme.muted, width: state_width) if state
        screen.text(rect.x + 1, rect.y, QUERY_PREFIX, Theme.accent)
        base = rect.x + 1 + QUERY_PREFIX.size
        screen.input_line(base, rect.y, @query, @qcx, @preedit, Theme.text_bright,
          width: rect.w - QUERY_PREFIX.size - 2 - state_width,
          colors: query_colors)
        return
      end

      chips = state ? [{screen.fit(state, {rect.w - 3, 0}.max), Theme.muted}] : ql_bar_chips(rect.w).map { |(_, text, color)| {text, color} }
      lx = Frame.right_text_chain(screen, rect.right - 1, rect.y, rect.x + 2, chips)

      left_w = lx - rect.x - 2
      return if left_w <= 0
      if !@query.blank?
        # The committed query stays highlighted — this readout is what you scan to
        # check how the active filter is actually being read.
        qx = screen.text(rect.x + 1, rect.y, ": ", Theme.muted, width: left_w)
        room = rect.x + 1 + left_w - qx
        screen.styled_text(qx, rect.y, @query, query_colors, Theme.text, width: room) if room > 0
      else
        # No QL query typed — whether or not a Scope lens is active. The key, not the grammar
        # (that is named once `/` opens), and not "(in-scope only)": the Scope lens is already
        # signalled by the `s` chip on the right, and the next move here is to ADD a query.
        screen.text(rect.x + 1, rect.y, Shortcut.filter_prompt(@registry, "history.query", left_w), Theme.muted, width: left_w)
      end
    end

    # The filter bar's right cluster as `{tag, text, colour}`, RIGHT-TO-LEFT — the order
    # `Frame.right_text_chain` draws in.
    #
    # Right cluster: a scope-lens chip (always shown so the `s` toggle is discoverable) and,
    # when filtering, the row count. The scope lens is a filter too, so it lives on the filter
    # bar next to the QL query. The `⌁follow` toggle shares the scope chip's accent/muted dress
    # so the two read as one cluster, and the mark chip joins them rather than being placed by
    # hand afterwards.
    #
    # ONE tagged list, mapped for the paint and again for `ql_chip_at`, the way
    # `Chrome.top_bar_chips` feeds the top bar's own hit-test. The chips appear and disappear
    # (count, mark) and drop INDIVIDUALLY on a narrow bar, so a hit-test that rebuilt this
    # geometry by hand would have to repeat both rules and would drift the first time one of
    # them changed here.
    private def ql_bar_chips(width : Int32) : Array({Symbol, String, Color})
      chips = [] of {Symbol, String, Color}
      if filtering?
        # @rows is capped at PAGE by the search LIMIT; show "N+" at the cap so the count
        # isn't silently misread as the exact match total when more actually match.
        chips << {:count, @rows.size >= PAGE ? "#{PAGE}+" : @rows.size.to_s, Theme.muted}
      end
      scope_on = @scope.try(&.active?) == true
      scope_key = key_label("scope.toggle-lens", "s")
      chips << (scope_on ? {:scope, "#{scope_key} scope:on(#{@scope.try(&.size) || 0})", Theme.accent} : {:scope, "#{scope_key} scope:off", Theme.muted})
      # `⌁follow`, and NOT `f:follow`: the key audit's F3 took the bare `f` back for the two
      # tiers it settles into (freeze in evidence contexts, find on the sub-tab strip), so
      # follow is `space → f` now. A chip that still printed `f:` would name a key nothing
      # answers. The chip stays CLICKABLE and stays accent-when-on, which is the discoverability
      # the `s scope` chip beside it is carrying for its own toggle.
      chips << if @follow
        {:follow, "⌁follow", Theme.accent}
      elsif (unseen = unseen_count) == 0
        {:follow, "follow:off", Theme.muted}
      else
        {:follow, "follow:off +#{unseen}", Theme.yellow}
      end
      # LEFT of `⌁follow` — the chain draws rightmost-first, so it is pushed after it. Always
      # shown, like the scope chip and for the same reason: a mode nothing advertises is a mode
      # nobody finds. Accent when a view is narrowing, muted `v:all` when none is, so the key is
      # visible before it is ever used. Lowercase like every chip beside it — the view's own name
      # keeps its casing everywhere it is a name rather than a chip.
      chips << view_chip
      # Only while hiding. Unlike `s` and `v`, the toggle has no bare key to advertise — its door
      # is the `v` picker's top row, which the `v:` chip beside this already points at — so a
      # muted `static:shown` would spend a dozen columns of a crowded bar announcing a default.
      chips << {:static, "static:hidden", Theme.accent} if @hide_static
      if mark = mark_chip_text
        chips << {:mark, mark, Theme.accent}
        # On split terminals give the selection and Follow priority over
        # redundant inactive indicators. Keep paint and click order identical.
        if chips.sum { |(_, label, _)| Screen.draw_width(label) + 1 } > width - 2
          chips.reject! { |(tag, _, _)| (tag == :scope && !scope_on) || (tag == :view && !active_view) }
          chips.sort_by! { |(tag, _, _)| tag == :mark ? 0 : (tag == :follow ? 1 : 2) }
        end
      end
      chips
    end

    # Which filter-bar chip is under (mx, my) — :count | :scope | :follow | :view | :static | :mark, or
    # nil for a miss. Same geometry as the paint, off the same tagged list.
    #
    # nil while the bar is in EDIT mode: `render_ql_bar` returns before the cluster there, so
    # those cells hold the query being typed and a click on them must not toggle a lens the
    # operator cannot see.
    def ql_chip_at(rect : Rect, mx : Int32, my : Int32) : Symbol?
      return nil if @querying || @searching_shown || @search_error
      list_rect, _ = list_split(rect)
      return nil if list_rect.empty? || my != list_rect.y
      Frame.right_text_chain_hit(mx, my, list_rect.y, list_rect.right - 1, list_rect.x + 2,
        ql_bar_chips(list_rect.w).map { |(tag, text, _)| {tag, text} })
    end

    # True when (mx, my) is on the filter bar row itself — the query readout / `/ filter` hint
    # left of the chip cluster, which a click opens for editing the way `/` does. The chips are
    # ON this row too, so `ql_chip_at` is asked FIRST (see HistoryController#handle_click); what
    # is left is the field, and treating its whole span as the target (rather than the drawn
    # glyphs alone) is what makes it read as a text box.
    def ql_bar_at?(rect : Rect, mx : Int32, my : Int32) : Bool
      list_rect, _ = list_split(rect)
      return false if list_rect.empty?
      my == list_rect.y && mx >= list_rect.x && mx < list_rect.right
    end

    # Mark count (#442), drawn right-to-left ending just left of `right_x`; returns the new
    # left edge of the chip cluster. Always shown while any mark is set — marks deliberately
    # survive a tab switch, so this chip is what keeps the set from being invisible when you
    # come back. The hidden split covers marks the current filter/window doesn't show, so the
    # count never silently exceeds what's on screen.
    # The mark chip's TEXT, or nil when there is nothing marked. It used to place itself,
    # which is why it needed a `right_x` and its own too-narrow guard; as a string it joins
    # the same chain as its neighbours and `Frame.right_text_chain` drops it on a narrow bar
    # for the same reason it drops any of them.
    # The widest a view LABEL may render in the chip. Every other chip on this bar has a bounded
    # label; a view's is operator-typed, and `Frame.right_text_chain` drops an overlong chip
    # WITHOUT advancing its cursor — so an untruncated one would silently hand its slot to the
    # mark chip, and shrink the query readout beside it for nothing.
    #
    # Every builtin fits under this by construction — `SavedViews::CHIP_LABELS` shortens the one
    # that did not — and `spec/tui/history_view_mode_spec.cr` holds them to it, so the `fit`
    # below truncates operator-typed names ONLY, the one case where an ellipsis is honest.
    VIEW_CHIP_NAME_MAX = 16

    # `Screen.fit`, not `screen.fit`: this is measured by the hit-test as well as drawn, and
    # the hit-test has no Screen. The truncation is stateless either way.
    private def view_chip : {Symbol, String, Color}
      view_key = key_label("history.view", "v")
      if v = active_view
        {:view, "#{view_key}:#{Screen.fit(v.chip_label, VIEW_CHIP_NAME_MAX)}", @view_broken ? Theme.red : Theme.accent}
      else
        {:view, "#{view_key}:#{SavedViews.all_view.chip_label}", Theme.muted}
      end
    end

    private def key_label(id : String, fallback : String) : String
      Shortcut.badge(@registry, id, fallback)
    end

    private def mark_chip_text : String?
      return nil if @marks.empty?
      hidden = marked_hidden_count
      hidden > 0 ? "#{@marks.size} marked ·#{hidden} hidden" : "#{@marks.size} marked"
    end

    # Static pools for low-cardinality fields; `host:` is DISTINCT from the store
    # (capped + prefix-filtered) so a large History stays cheap to complete.
    #
    # The CLOSED-set fields complete from `QL`'s own vocabulary lists (`SCOPE_VALUES`,
    # `SOURCE_VALUES`, `PROTO_VALUES`, `FLAG_VALUES`) rather than from copies here, because the
    # colour-rule overlay completes the same fields through `InterceptFilter.suggest_values` and
    # a second copy is how the two came to offer different sets. The pools written out here are
    # SAMPLES of open-ended fields (`status:`, `size:`, `dur:`) — no list can be their whole
    # vocabulary, so there is nothing for a shared constant to be the truth of.
    private def suggest_values(field : String, prefix : String) : Array(String)
      p = prefix.downcase
      values = case field
               when "scheme"                             then ["http", "https"]
               when "proto"                              then QL::PROTO_VALUES
               when "method"                             then METHOD_VAL
               when "status"                             then ["2xx", "3xx", "4xx", "5xx", ">=400", ">=500", "200", "301", "302", "401", "403", "404", "500", "502", "503"]
               when "host"                               then host_values_for(prefix)
               when "size"                               then [">10000", ">100000", "<1000"]
               when "scope", "src", "via"                then QL::CLOSED_VALUES[field]
               when "stub", "rewritten", "static", "llm" then QL::FLAG_VALUES
               when "cache"                              then QL::CACHE_VALUES
               when "dur"                                then [">500", ">1s", ">=200", "<100"]
               else                                           return [] of String
               end
      # host_values_for is already prefix-filtered by SQL; still apply starts_with so a
      # stale cache entry can't surface a non-matching host if the key ever drifts.
      values.select(&.downcase.starts_with?(p)).map { |v| "#{field}:#{FilterAst.quote(v)}" }
    end

    # DISTINCT hosts for the typed prefix. Cached per prefix so Tab + suggestion
    # re-renders on the same token don't re-query SQLite every frame.
    private def host_values_for(prefix : String) : Array(String)
      key = prefix.downcase
      if @host_suggest_prefix == key
        @suggestions_pending = @host_suggest_pending
        return @host_suggest_values
      end
      store = @suggest_store
      @host_suggest_prefix = key
      if handler = @host_suggest_handler
        @host_suggest_values = [] of String
        @suggestions_pending = @host_suggest_pending = true
        handler.call(prefix)
        return @host_suggest_values
      end
      @host_suggest_values = store ? store.distinct_hosts(prefix: prefix, limit: 16) : [] of String
      @host_suggest_values
    end

    def invalidate_host_suggest_cache : Nil
      @host_suggest_prefix = nil
      @host_suggest_values = [] of String
      @host_suggest_pending = false
    end

    def apply_host_suggestions(prefix : String, values : Array(String)) : Nil
      return unless @host_suggest_prefix == prefix.downcase
      @host_suggest_values = values
      @host_suggest_pending = false
      sync_popup
    end

    def fetch_host_suggestions(store : Store, prefix : String,
                               control : Store::QueryControl? = nil) : Array(String)
      store.distinct_hosts(prefix: prefix, control: control)
    end

    def refresh_host_suggestions(now : Time::Instant) : Bool
      return false unless @host_suggest_dirty && now >= @host_suggest_refresh_at
      @host_suggest_dirty = false
      @host_suggest_refresh_at = now + FILTER_FLUSH_INTERVAL
      invalidate_host_suggest_cache
      true
    end

    # `@rows` is the windowed query result the draw loop walks, and it is what the tail
    # clamp is measured against: on_event's `@scroll += 1` (not-following) and the trim
    # clamp can both leave @scroll above (rows.size - list_h). See `Viewport.clamp_scroll`.
    private def ensure_visible(list_h : Int32) : Nil
      @scroll = Viewport.scroll_to_show(@selected, @scroll, list_h, @rows.size)
    end

    private def sync_seen : Nil
      @seen_id = newest_id || @seen_id if @follow || @seen_id.nil?
    end

    private def newest_id : Int64?
      return nil if @rows.empty?
      return @rows.max_of(&.id) if @rows_rank
      newest_first? ? @rows.first.id : @rows.last.id
    end

    # Rows newer than `@seen_id`; the rows are id-sorted, so a bisect rather than a scan.
    def unseen_count : Int32
      return 0 unless seen = @seen_id
      return @rows.count { |row| row.id > seen } if @rows_rank
      if newest_first?
        @rows.bsearch_index { |r| r.id <= seen } || @rows.size
      else
        @rows.size - (@rows.bsearch_index { |r| r.id > seen } || @rows.size)
      end
    end

    # Position of `id` in @rows. Sorted id-DESC (newest first) or id-ASC (oldest
    # first) per Settings.history_list_order — O(log n) binary search either way.
    private def index_of(id : Int64) : Int32?
      return @rows.index { |row| row.id == id } if @rows_rank
      lo = 0
      hi = @rows.size - 1
      desc = newest_first?
      while lo <= hi
        mid = (lo + hi) // 2
        mid_id = @rows[mid].id
        return mid if mid_id == id
        if desc
          if mid_id > id
            lo = mid + 1 # descending: smaller ids to the right
          else
            hi = mid - 1
          end
        else
          if mid_id < id
            lo = mid + 1 # ascending: larger ids to the right
          else
            hi = mid - 1
          end
        end
      end
      nil
    end

    private def nearest_row_index(id : Int64) : Int32?
      return nil if @rows.empty?
      best_idx = 0
      best_diff = (@rows[0].id - id).abs
      @rows.each_with_index do |r, i|
        diff = (r.id - id).abs
        if diff < best_diff
          best_diff = diff
          best_idx = i
        end
      end
      best_idx
    end

    private def window_max : Int32
      @follow && !cursor_held? ? {PAGE, @max_rows}.min : @max_rows
    end

    # Drop the oldest rows so the window stays at `window_max`. Newest-first: oldest
    # are at the END (pop). Oldest-first: oldest are at the START (shift).
    #
    # A cursor held under a card (`cursor_hold`) is never trimmed away: the card's verb will
    # read it, and a clamp onto a neighbour would retarget that verb to a flow nobody chose.
    # The window grows past MAX_ROWS instead, by the captures that land while the card is up,
    # and the first un-held insert (which snaps the cursor back to the tail) trims it again.
    #
    # A preview-pane hold gets the same exemption with a ceiling. Focus can sit in the preview
    # through a whole unattended crawl, and unbounded, the window kept one row per capture for
    # as long as it did. Past PREVIEW_HOLD_GROWTH × MAX_ROWS the held row is trimmed like any
    # other and the cursor resumes following at the tail: no verb is waiting on it, and a
    # preview that changes after thousands of arrivals is the lesser surprise. A card is never
    # released that way, because its verb would then run on a flow nobody chose.
    private def trim_window : Nil
      drop = @rows.size - window_max
      released = false
      if @follow && cursor_held?
        keep = newest_first? ? @rows.size - 1 - @selected : @selected
        if @cursor_hold.call || @rows.size <= @max_rows * PREVIEW_HOLD_GROWTH
          drop = {drop, keep}.min
        else
          released = drop > keep
        end
      end
      return if drop <= 0
      @hidden_marks = nil
      if newest_first?
        @rows.pop(drop)
      else
        @rows.shift(drop)
        @selected = {@selected - drop, 0}.max
        @scroll = {@scroll - drop, 0}.max
      end
      @selected = follow_index if released
      @selected = @selected.clamp(0, {@rows.size - 1, 0}.max)
      @scroll = @scroll.clamp(0, {@rows.size - 1, 0}.max)
    end

    # Moves when what the detail shows may have changed, so a reader of its text (an open ^F
    # prompt) knows when to read it again.
    def detail_revision : Int64
      expire_detail_view
      @detail_revision
    end

    # The detail content as a windowed view (request/response head + body with HTTP
    # syntax highlighting). The non-HTTP panes — raw h2 frames, WebSocket messages,
    # opaque gRPC hex — are bounded, so they go in `head` (eager, wrapped plain);
    # only a plain request/response body is windowed (styled per visible line).
    private def detail_view : DetailView
      expire_detail_view
      @detail_cache ||= build_detail_view
    end

    # theme switched → rebuild with new colours; schema loaded/cleared → rebuild the tree
    private def expire_detail_view : Nil
      if @detail_cache_rev != Theme.revision || @detail_schema_rev != Protobuf::Schemas.revision
        drop_detail_cache
      end
      @detail_cache_rev = Theme.revision
      @detail_schema_rev = Protobuf::Schemas.revision
    end

    # Drop the memoized detail view AND its per-line styled-body cache together — the styled
    # lines are built from the current view (theme colours + pretty/raw body), so the two MUST
    # move in lockstep. Every site that invalidates the detail view goes through here (mirrors
    # RepeaterView#drop_resp_view_cache).
    private def drop_detail_cache : Nil
      @detail_revision += 1
      @detail_word_press = nil
      @detail_cache = nil
      @split_companion = nil
      @companion_rows = nil
      @reflect_marks = @companion_marks = nil
      @detail_styled_cache.clear
      # …and the wrap memo, which is keyed by (line index, width) only: new content at the
      # same index would be laid out against the OLD line's breaks. `refresh_detail` reaches
      # here without touching the anchor (by design — it must not scroll a live-updating
      # flow), so the anchor is deliberately left alone; `Wrap.rows` re-clamps a sub-row that
      # the new content made too large.
      clear_detail_lines
    end

    # Ceiling on the styled-body memo (a visible window is ~tens of lines, so this covers many
    # screens of local scroll while capping memory on a huge body; on overflow the whole memo is
    # dropped and the next frame re-styles just the visible window). Mirrors RepeaterView.
    DETAIL_STYLED_CACHE_CAP = 2048

    # The styled line at absolute index `li`, memoized for BODY lines only — head/trailer are
    # already-materialised arrays (DetailView#line_at returns them directly), so they skip the
    # memo. Without this a held/scrolling detail re-tokenises every visible body line each frame.
    private def styled_detail_line(dv : DetailView, li : Int32) : Highlight::Line
      hs = dv.head.size
      return dv.line_at(li) if li < hs || li >= hs + dv.body.size # head or trailer → pre-built
      if cached = @detail_styled_cache[li]?
        return cached
      end
      @detail_styled_cache.clear if @detail_styled_cache.size >= DETAIL_STYLED_CACHE_CAP
      @detail_styled_cache[li] = dv.line_at(li)
    end

    EMPTY_LINES = [] of Highlight::Line
    EMPTY_BODY  = Highlight::BodyLines.empty

    private def build_detail_view : DetailView
      detail = @detail
      return DetailView.new(EMPTY_LINES, EMPTY_BODY, :text, EMPTY_LINES) unless detail
      if @detail_pane == :frames && (frames = @detail_frames)
        head = log_head(frame_lines(frames, detail.h2_stream_id, h3: detail.http_version == "HTTP/3"),
          @detail_frames_total, frames.size, "frames")
        return DetailView.new(head, EMPTY_BODY, :text, EMPTY_LINES)
      end
      if @detail_pane == :messages && (msgs = @detail_ws)
        head = ws_pane_lines(msgs)
        if q = @ws_narrow
          head.unshift(Highlight::Line.new)
          head.unshift([Highlight::Span.new(Hotkeys.expand_menu_paths(@registry,
            "— narrowed to messages matching “#{q}”: #{@detail_ws_total} of #{@ws_narrow_of} · " \
            "{space:detail.narrow-messages} shows all —"), Theme.yellow)] of Highlight::Span)
        end
        return DetailView.new(head, EMPTY_BODY, :text, EMPTY_LINES)
      end
      if @detail_pane == :events
        # Derived view: content-decode + split into SSE events at render time — no
        # table, like the gRPC framing pane (shared with `gori run show` / MCP).
        window = Sse.response_window(detail.response_head, detail.response_body, limit: DETAIL_LOG_CAP, latest: true)
        head = log_head(window.lines(detail.event_times), window.total, window.events.size, "events")
        return DetailView.new(head, EMPTY_BODY, :text, EMPTY_LINES)
      end
      # Decoded-protocol panes (SAML/JWT/GRAPHQL/PARAMS) — derived projections styled
      # eagerly (bounded; shared with `gori run show` / MCP).
      if dv = decoded_pane_view
        return dv
      end
      if @detail_pane == :interim && (interims = @detail_interims)
        return interim_view(interims)
      end
      # ORIGINAL is a request too, and renders through the same path as REQUEST; ORIGINAL RESP
      # through RESPONSE's.
      original = case @detail_pane
                 when :original      then @detail_original
                 when :original_resp then @detail_original_resp
                 end
      request = @detail_pane == :request || @detail_pane == :original
      # A failed/pending flow has no response bytes — surface WHY (like Repeater does)
      # instead of a blank pane.
      if !request && original.nil? && ((rh = detail.response_head).nil? || rh.empty?)
        span = if (err = detail.error) && Gori::Interceptor.dropped?(err)
                 # The operator's own decision, not a failure (#1378): say which leg never went on.
                 leg = err == Gori::Interceptor::DROP_REQUEST_REASON ? "the request was never sent upstream" : "the response was not delivered to the client"
                 Highlight::Span.new("— dropped at Intercept: #{leg} —", Theme.yellow)
               elsif (err = detail.error) && !err.empty?
                 Highlight::Span.new("upstream error: #{err}", Theme.red)
               elsif detail.row.state.aborted?
                 Highlight::Span.new("— connection aborted (no response captured) —", Theme.yellow)
               elsif detail.row.state.pending?
                 Highlight::Span.new("— waiting for response… —", Theme.muted)
               else
                 Highlight::Span.new("— no response —", Theme.muted)
               end
        return DetailView.new([[span]], EMPTY_BODY, :text, EMPTY_LINES)
      end
      head, body = if original
                     original
                   elsif request
                     {detail.request_head, detail.request_body}
                   else
                     {detail.response_head, detail.response_body}
                   end
      # Pretty also folds an h2 request's split `cookie` fields into one line (#1817), and an h3
      # one's: RFC 9114 §4.2.1 lets HTTP/3 split them the same way.
      cookies_folded = false
      if @pretty && request && head && {"HTTP/2", "HTTP/3"}.includes?(detail.http_version) && (folded = Pretty.fold_h2_cookies(head))
        head = folded
        cookies_folded = true
      end
      stored_bytes = body.try(&.size.to_i64) || 0_i64
      wire_bytes = if original
                     stored_bytes # kept whole: nothing was capped
                   elsif request
                     detail.request_wire_body_size
                   else
                     detail.response_wire_body_size
                   end
      truncated = stored_bytes < wire_bytes

      trailer = [] of Highlight::Line
      if truncated
        trailer << Highlight::Line.new
        trailer << [Highlight::Span.new(
          "— body truncated at capture cap, #{stored_bytes} of #{wire_bytes} bytes — raise in Settings → Network / capture_max_mib —",
          Theme.yellow)]
      end
      # Advisories and the provenance note are NOT here: they are gori's sentences about
      # the exchange, not about this pane's bytes, and they live in the footer strip under
      # the text (`render_detail_footer`). The trailer keeps only what describes the body
      # above it — the capture-cap truncation and the decode note.

      # gRPC: bounded framed view — style eagerly into `head`. Flagged binary so the
      # reveal-whitespace path is gated off (like any other binary body): the raw bytes
      # would desync the terminal if rendered as text (the very 잔상 the binary placeholder
      # avoids). Hex (^X) stays available on this pane.
      #
      # PRETTY (`p`) is what switches each payload between the schema-less protobuf tree and
      # the per-message hex preview — the SAME control that reflows a JSON body two branches
      # down, so there is no new step in the BODY → PRETTY → HEX → SSE → FRAMES chain and no
      # new key to learn. `grpc: true` tells the mode strip to offer it here, which `binary`
      # alone suppresses.
      # `scan_call`: a Connect stream or unary protobuf body takes this pane too — and the
      # REQUEST head is what names a unary Connect call on either pane.
      if body && !body.empty? && (deframed = Proxy::H2::Grpc.scan_call(detail.request_head, head, body))
        ls = Highlight.message(head, nil, request)
        ls << Highlight::Line.new
        # The `.proto` lens, when the project has one: the flow's own path IS the binding
        # (`/package.Service/Method` names the input and output message), and REQUEST vs
        # RESPONSE picks which end of the rpc this pane is showing. nil — no descriptor set
        # loaded, a non-gRPC path, an rpc the set does not declare — renders as it always did.
        binding = Protobuf::Schemas.resolve(detail.row.target, request: request)
        ls.concat(wrap(grpc_lines(head, deframed, @pretty, binding)))
        msgs = deframed[0]
        return DetailView.new(ls, EMPTY_BODY, :text, trailer, pretty: @pretty, binary: true, grpc: true,
          grpc_json: msgs.any?(&.json) && msgs.all? { |msg| msg.json || msg.trailer })
      end

      # Plain body → WINDOWED. Decode compressed/chunked bodies for display
      # (gzip/deflate/br/zstd + de-chunk); storage stays the raw wire bytes. The head
      # is styled eagerly; the (possibly multi-MiB) body stays as lazy BodyLines and
      # is styled per visible line at render — so opening a huge response doesn't freeze.
      display, decode_note = Proxy::Codec::ContentDecode.decode(head, body)
      src = display || body
      # Binary bodies (images/webp/fonts/media/…) are NOT text: decoding their raw
      # bytes as UTF-8 and rendering them yields garbage AND — worse — the accidental
      # wide/emoji graphemes among the bytes desync the terminal's cursor tracking, so
      # the diff-renderer leaves stray glyphs it can never reach (the reported "잔상").
      # Show a placeholder and point at the byte-exact hex view (^X), like Burp/mitmproxy.
      doc = binary_document_view(head, src)
      if (b = src) && !b.empty? && binary_body?(b) && doc.nil?
        head_lines = Highlight.message_windowed(head, nil, request).head
        head_lines << Highlight::Line.new
        head_lines << [Highlight::Span.new(
          "— binary body (#{Fmt.size(b.size.to_i64)}) — not shown as text; press ^X for the hex view —", Theme.muted)]
        return DetailView.new(head_lines, EMPTY_BODY, :text, trailer, pretty: cookies_folded, binary: true)
      end
      # Pretty-print AFTER decode (so JSON/XML/… are reflowed from the decoded bytes),
      # display only — storage is untouched. nil = leave raw. `pretty.kind` overrides
      # the styler when the reflow is no longer the content-type's language.
      # `doc` when there was one — reusing it rather than parsing the body a second time on
      # every redraw, which is what a bare `Pretty.format` here did whenever the header claimed
      # a document and the render came back nil (a lying header, or a projection over the size
      # ceiling): the whole parse repeated per frame for a body that was never going to render.
      pretty = doc || if @pretty
        Pretty.format(head, src, decode_unicode: @decode_unicode)
      elsif @decode_unicode
        Pretty.decode_unicode_json(head, src)
      end
      # A binary document's note rides the DECODE note, not the reflow's silence. A reflow
      # rearranges the body's own text and the operator asked for it with `p`; this pane is
      # showing a different FORMAT from the one on the wire, and a reader who cannot tell that
      # from the pane would report the origin as sending JSON.
      if d = doc
        decode_note = decode_note ? "#{decode_note} · #{d.note}" : d.note
      end
      pretty_kind = pretty.try(&.kind)
      decoded_ranges = pretty.try(&.decoded_ranges) || [] of Highlight::DecodedRange
      protected_linefeeds = pretty.try(&.protected_linefeeds) || [] of Int32
      win = Highlight.message_windowed(head, pretty.try(&.bytes) || src, request,
        kind: pretty_kind, decoded_ranges: decoded_ranges, protected_linefeeds: protected_linefeeds)
      if decode_note
        note = [] of Highlight::Line
        note << Highlight::Line.new
        # Green is a CLEAN read of the whole body. A note that names a stream gori could not
        # finish (`(stream truncated)`, `(partial — …)`), or bytes past the last chunk, is not
        # one: the pane is showing less than the wire carried, and green there reads as "this is
        # the response".
        incomplete = {"unsupported", "error", "truncated", "partial", "the last chunk"}.any? { |w| decode_note.includes?(w) }
        color = incomplete ? Theme.yellow : Theme.green
        note << [Highlight::Span.new("— #{decode_note} —", color)]
        trailer = note + trailer # decode note before the truncation note
      end
      if p = pretty
        if @decode_unicode && p.unicode_escape_count > 0
          note = [] of Highlight::Line
          note << Highlight::Line.new
          note << [Highlight::Span.new("— #{p.note} —", Theme.accent)]
          trailer = note + trailer
        end
      end
      # No pretty trailer: the "PRETTY" mode indicator in the pane header already
      # signals the reflow, so the "— pretty: … —" footer is redundant (and Repeater
      # never showed one — this keeps the two response views consistent).
      count = pretty.try(&.unicode_escape_count) || Pretty.unicode_escape_count(head, src)
      DetailView.new(win.head, win.body, win.kind, trailer,
        pretty: cookies_folded || (@pretty && (pretty.try(&.reflowed) || false)),
        decoded_ranges: decoded_ranges,
        unicode_escape_count: count,
        unicode_decoded: @decode_unicode && count > 0,
        reflect_head: request ? nil : head, source: src)
    end

    # How many leading bytes to sniff for the binary heuristic. Binary formats carry
    # NUL in their header/framing, so a bounded prefix scan is enough — and keeps this
    # O(1) on a multi-MiB body rather than walking every byte on each cache rebuild.
    BINARY_SNIFF_LIMIT = 8192

    # A body is treated as binary (→ hex view, not text) when a NUL byte appears in its
    # leading bytes — the classic git/grep detector. Real text, including UTF-8 Korean/
    # CJK/emoji, never contains NUL; images, fonts, media and protobufs do.
    # A msgpack / CBOR body rendered as JSON, or nil when this is not one (or the reflow is
    # off, or the bytes are not the document the header claims).
    #
    # Attempted BEFORE the binary placeholder, and the placeholder skipped only when it
    # produced something. Both formats encode the integer 0 as a NUL byte, so essentially every
    # real body of either trips the NUL sniff — without this the pretty branch below it is dead
    # code for exactly the two formats it was added for. Exempting on the content-type ALONE
    # would be worse than not doing it: raw bytes into the pane whenever the reflow is off
    # (`p`) or the header lied, which is the terminal-corrupting garbage the placeholder is for.
    #
    # It also spares the redraw a second parse: `build_detail_view` reuses this result rather
    # than calling `Pretty.format` again below.
    private def binary_document_view(head : Bytes?, src : Bytes?) : Pretty::Result?
      return nil unless @pretty && MediaType.binary_document?(MediaType.of(head))
      Pretty.format(head, src)
    end

    private def binary_body?(bytes : Bytes) : Bool
      n = {bytes.size, BINARY_SNIFF_LIMIT}.min
      n.times { |i| return true if bytes[i] == 0u8 }
      false
    end

    # Wrap pre-formatted plain strings (frames / ws / gRPC hex) as single-span
    # body-text lines so they share the styled rendering path.
    private def wrap(strs : Array(String)) : Array(Highlight::Line)
      # `.scrub` maps invalid UTF-8 to U+FFFD (width-1) so stray bytes in a WS text
      # payload or SSE data line never desync the terminal — the same guard every
      # sibling surface (Repeater/CLI/MCP) already applies on this byte→line seam.
      strs.map { |s| [Highlight::Span.new(s.scrub, Theme.text)] of Highlight::Span }
    end

    # Wrap a bounded log (frames/messages) and, when the window dropped older rows,
    # prepend a visible note so nothing is hidden silently (this is a wire-inspection
    # tool). `shown` is the loaded window size; `total` the full count in SQLite.
    private def log_head(lines : Array(String), total : Int32, shown : Int32, what : String) : Array(Highlight::Line)
      with_log_window_note(wrap(lines), total, shown, what)
    end

    private def with_log_window_note(head : Array(Highlight::Line), total : Int32, shown : Int32, what : String) : Array(Highlight::Line)
      if total > shown
        head.unshift(Highlight::Line.new) # blank separator beneath the note
        head.unshift([Highlight::Span.new(
          "— showing the latest #{shown} of #{total} #{what}; #{total - shown} older not loaded —", Theme.yellow)] of Highlight::Span)
      end
      head
    end

    # Renders a gRPC body as framed messages, each payload shown as the schema-less protobuf
    # wire-format tree (`tree: true`, which is what PRETTY means on this pane) or as a hex
    # preview (PRETTY off). Protobuf stopped being opaque without a `.proto` when the decoder
    # landed: the wire format carries every field's number and type, so `gori run history show
    # --format json` and MCP `get_flow` have both shown the tree since. Hex remains the honest
    # view for a payload the decoder cannot make sense of, and for verifying octets — `p`
    # switches back to it in place, and `^X` still dumps the whole body byte-exact.
    #
    # `scan`, not `messages`: the tail bytes that could NOT be framed are the finding in a
    # gRPC parser test, and `messages` drops them. A body whose length prefix claims more
    # than arrived rendered here as "(no complete gRPC messages)" with no byte count —
    # indistinguishable from a body that simply is not gRPC, while `gori run show
    # --format json` reported it in full.
    #
    # `frames` is `Grpc.scan_call`'s: through `scan_wire`, a grpc-web-text body's frames are
    # base64-decoded and any `Content-Encoding` undone first — scanning the raw bytes finds a
    # length prefix made of base64 or gzip octets and reports nothing.
    private def grpc_lines(head : Bytes?, frames : {Array(Proxy::H2::Grpc::Message), Int32}, tree : Bool,
                           binding : Protobuf::Schemas::Binding? = nil) : Array(String)
      msgs, residual = frames
      note = Proxy::H2::Grpc.framing_error(residual)
      return ["(no complete gRPC messages — streaming or partial)"] if msgs.empty? && note.nil?
      # Each compressed message inflated ONCE (#1629), shared by the legend and the rows.
      encoding = Proxy::H2::Grpc.encoding(head)
      plains = Proxy::H2::Grpc.payloads(msgs, encoding)
      lines = [] of String
      # The legend belongs above the messages and exactly once — see ProtobufTree::NOTE.
      if ProtobufTree.legend?(msgs, plains, tree)
        # With a schema resolved the `|` legend is no longer true of what is drawn, so the
        # line that explains the tree is swapped for the one that names the schema — same
        # slot, same "exactly once" rule.
        lines << (binding ? ProtobufTree.schema_note(binding) : ProtobufTree::NOTE)
      end
      msgs.each_with_index do |m, i|
        if m.trailer
          lines << "▸ trailer  #{m.data.size}b"
          # `status_label`, so this pane names the code the way the Repeater transcript does.
          # For a grpc-web flow this row is the ONLY place the call's outcome appears (there
          # are no HTTP trailers to merge into the head), and `grpc-status: 7` on its own asks
          # the operator to go look the number up.
          plain = plains[i]
          if plain.is_a?(String)
            lines << "  ⚠ #{plain}"
            next
          end
          Proxy::H2::Grpc.trailer_headers(plain).each do |k, v|
            lines << "  #{k}: #{k == "grpc-status" ? Proxy::H2::Grpc.status_label(v) : v}"
          end
        else
          # A Connect end-stream message carries the call's outcome, as JSON text.
          label = m.end_stream ? "end-stream" : "message ##{i + 1}"
          lines << "▸ #{label}  #{m.data.size}b  #{ProtobufTree.compression_note(m, plains[i], encoding)}".rstrip
          lines.concat(grpc_payload_lines(m, plains[i], tree, binding))
        end
      end
      lines << "⚠ #{note}" if note
      lines
    end

    # One gRPC message's payload, under its header line. `ProtobufTree.decode?` owns the
    # carve-outs (compressed / trailer), shared with the Repeater transcript so the two panes
    # cannot disagree about which payloads are protobuf.
    #
    # `plain` is the message's inflated payload, or why it has none — the hex keeps the WIRE
    # octets either way, and a compressed one that did not inflate says why above them.
    private def grpc_payload_lines(m : Proxy::H2::Grpc::Message, plain : Bytes | String, tree : Bool,
                                   binding : Protobuf::Schemas::Binding? = nil) : Array(String)
      if m.json && plain.is_a?(Bytes) && tree
        return ProtobufTree.json_lines(plain, "  ")
      end
      unless plain.is_a?(Bytes) && ProtobufTree.decode?(m, plain, tree)
        return plain.is_a?(String) && tree ? ["  ⚠ #{plain}"] + hex_preview(m.data) : hex_preview(m.data)
      end
      ProtobufTree.lines(Protobuf.decode(plain), indent: "  ",
        schema: binding.try(&.schema), type: binding.try(&.type))
    end

    private def hex_preview(data : Bytes, max : Int32 = 64) : Array(String)
      slice = data[0, {data.size, max}.min]
      lines = [] of String
      slice.each_slice(16) do |chunk|
        hex = chunk.map(&.to_s(16).rjust(2, '0')).join(' ')
        ascii = chunk.map { |b| 0x20 <= b <= 0x7e ? b.unsafe_chr : '.' }.join
        lines << "  #{hex.ljust(48)} #{ascii}"
      end
      lines << "  … (#{data.size - max} more bytes)" if data.size > max
      lines
    end

    # Renders the connection's raw h2 frame log; `*` marks this flow's stream so
    # the surrounding multiplexed traffic stays visible (P7, desync insight).
    # `h3` picks the vocabulary: the same type number is a different frame on each protocol
    # (4 is SETTINGS on both, 3 is RST_STREAM on one and CANCEL_PUSH on the other), and an
    # HTTP/3 frame has no flags to show (#825).
    private def frame_lines(frames : Array(Store::H2Frame), stream_id : Int64?, h3 : Bool = false) : Array(String)
      return ["(no frames)"] if frames.empty?
      frames.map do |f|
        arrow = f.direction == "out" ? "→" : "←"
        mark = f.stream_id == stream_id ? "*" : " "
        if h3
          name = f.type < 0 ? "TYPE#{f.type}" : Proxy::H3::Frame.name(f.type.to_u64)
          "#{arrow}#{mark}#{name.ljust(12)} stream=#{f.stream_id} #{f.length}b"
        else
          name = Proxy::H2::Frame::Type.from_value?(f.type).try(&.to_s) || "TYPE#{f.type}"
          "#{arrow}#{mark}#{name.ljust(12)} stream=#{f.stream_id} flags=0x#{f.flags.to_s(16).rjust(2, '0')} #{f.length}b"
        end
      end
    end

    # One line per captured frame: direction, the frame's SHAPE where it departs from an
    # ordinary masked TEXT frame, then what it carried.
    #
    # This pane used to read `text?` and nothing else, so every other frame collapsed into
    # `«binary Nb»` — a PING, a PONG, a CLOSE with its §5.5.1 code and reason, a message
    # reassembled from three frames, an RSV bit set, a client frame sent UNMASKED in violation
    # of §5.1 were all one indistinguishable line. `gori run show` and the Repeater transcript
    # both spelled them out, off `Store::WsMessage#shape_note` and `WsOutMessage#shape_label`;
    # this was the third renderer of the same rows, and the one an operator actually reads
    # while working a socket. The facts are V7's; only this pane could not see them.
    #
    # `Screen#cell` renders control bytes as spaces. Scrub invalid UTF-8 when building the
    # display line. `gori run show --format json|raw` and MCP `get_flow` expose the captured bytes.
    private def ws_message_line(m : Store::WsMessage) : Highlight::Line
      injected = m.injected?
      arrow = m.direction == "out" ? "→" : "←"
      arrow = m.direction == "out" ? "⇢" : "⇠" if injected # gori wrote it (#1630)
      note = m.shape_note
      prefix = note.empty? ? arrow : "#{arrow} #{note}"
      suffix = injected ? "  [injected]" : ""
      capacity = m.text? ? prefix.bytesize + 1 + m.payload.size + suffix.bytesize : 64
      line = String.build(capacity) do |io|
        io << prefix << ' '
        if m.control?
          io << m.control_detail
        elsif m.text?
          io.write(m.payload)
        else
          io << "«binary " << m.payload.size << "b»"
        end
        io << suffix
      end
      [Highlight::Span.new(line.scrub, injected ? Theme.accent : Theme.text)] of Highlight::Span
    end

    # Memoize the rows separately so live refreshes can update the notes independently.
    private def ws_pane_lines(msgs : Array(Store::WsMessage)) : Array(Highlight::Line)
      if @ws_message_theme != Theme.revision
        @ws_message_theme = Theme.revision
        @ws_message_lines = nil
      end
      lines = @ws_message_lines ||= msgs.map { |message| ws_message_line(message) }
      head = lines.empty? ? wrap(["(no websocket messages)"]) : lines.dup
      with_log_window_note(head, @detail_ws_total, msgs.size, "messages")
    end

    # --- decoded-protocol panes (SAML / JWT / GRAPHQL / PARAMS) --------------

    # The DetailView for the active decoded-protocol pane, or nil when the active pane
    # isn't one (each ivar was populated in decode_protocols, so the pane was offered).
    private def decoded_pane_view : DetailView?
      lines =
        case @detail_pane
        when :saml     then @detail_saml.try { |doc| saml_detail_lines(doc) }
        when :jwt      then @detail_jwts.empty? ? nil : jwt_detail_lines(@detail_jwts)
        when :graphql  then graphql_pane_lines
        when :ws_proto then @detail_ws_proto.empty? ? nil : ws_proto_pane_lines(@detail_ws_proto)
        when :rpc      then @detail_rpc.try { |ex| summary_pane_lines(JsonRpc.summary(ex), JsonRpc.display(ex)) }
        when :llm      then @detail_llm.try { |c| summary_pane_lines(LlmCall.summary(c), LlmCall.display(c)) }
        when :params   then @detail_form.try { |f| form_detail_lines(f) }
        end
      lines ? DetailView.new(lines, EMPTY_BODY, :text, EMPTY_LINES) : nil
    end

    # Max styled lines a decoded-protocol pane renders, so a pathological document
    # can't materialise a giant line array (the decoders cap their inputs too).
    DERIVED_LINE_CAP = 20_000

    # A "▸ …" accent header line introducing a decoded-protocol section.
    private def derived_header(text : String) : Highlight::Line
      [Highlight::Span.new("▸ #{text.scrub}", Theme.accent)] of Highlight::Span
    end

    # Append `raw`'s lines to `lines`, styled per `kind`, stopping at DERIVED_LINE_CAP.
    private def append_styled(lines : Array(Highlight::Line), raw : String, kind : Symbol) : Nil
      # Scrub before styling: decoded SAML/JWT/GraphQL payloads come from URL-/base64-
      # decoded bytes that can be invalid UTF-8, and the `:text`/`plain` styler keeps
      # them raw — matching the `.scrub` the CLI/MCP/decoded_view emitters apply.
      raw.scrub.split('\n').each do |ln|
        if lines.size >= DERIVED_LINE_CAP
          lines << [Highlight::Span.new("… (truncated)", Theme.yellow)] of Highlight::Span
          break
        end
        lines << Highlight.body_styled(ln, kind)
      end
    end

    # A summary header over a decoder's own text, styled as the JSON it mostly is (RPC / LLM).
    private def summary_pane_lines(summary : String, text : String) : Array(Highlight::Line)
      lines = [derived_header(summary), Highlight::Line.new]
      append_styled(lines, text, :json)
      lines
    end

    private def saml_detail_lines(doc : Saml::Doc) : Array(Highlight::Line)
      lines = [derived_header(Saml.summary(doc))]
      lines << Highlight::Line.new
      append_styled(lines, Saml.pretty_xml(doc.xml), :xml)
      lines
    end

    private def jwt_detail_lines(found : Array(Jwt::Found)) : Array(Highlight::Line)
      lines = [] of Highlight::Line
      shown = Fmt.token_previews(found.map(&.token))
      found.each_with_index do |f, i|
        lines << Highlight::Line.new if i > 0
        brief = f.brief
        lines << derived_header(brief ? "#{f.location} · #{brief}" : f.location)
        lines << [Highlight::Span.new(shown[i][0], Theme.muted)] of Highlight::Span
        lines << Highlight::Line.new
        append_styled(lines, f.decoded, :json)
      end
      lines
    end

    # The GRAPHQL pane: the request body's operation, the transcript's operations, or both —
    # a 101 flow has no body to decode and an HTTP flow has no frames, so in practice exactly
    # one of the two is populated. nil only when neither is (the pane was not offered).
    private def graphql_pane_lines : Array(Highlight::Line)?
      op = @detail_graphql
      ws = @detail_graphql_ws
      return nil if op.nil? && ws.empty?
      lines = [] of Highlight::Line
      append_styled(lines, Graphql.display(op), :graphql) if op
      unless ws.empty?
        lines << Highlight::Line.new unless lines.empty?
        lines << derived_header(GraphqlWs.summary(ws))
        lines << Highlight::Line.new
        append_styled(lines, GraphqlWs.display(ws), :graphql)
      end
      lines
    end

    # The WS-protocol pane: one accent header per decoded frame (who sent it, which frame it
    # came out of, the event/method/destination it names) with its payload under it. The
    # payload is styled as JSON because every framing here carries one — except STOMP, whose
    # `name: value` header block the JSON styler leaves as plain text, which is what it is.
    private def ws_proto_pane_lines(frames : Array(WsProto::Frame)) : Array(Highlight::Line)
      lines = [derived_header(WsProto.summary(frames))]
      lines << Highlight::Line.new
      frames.each do |f|
        break if lines.size >= DERIVED_LINE_CAP
        # Accent, but WITHOUT the `▸` the summary above carries — one marker per pane, so the
        # count/protocol line stays the thing the eye lands on first. The `→`/`←` that opens
        # every frame header is its own structure.
        lines << [Highlight::Span.new(WsProto.header(f).scrub, Theme.accent)] of Highlight::Span
        f.payload.try { |p| append_styled(lines, p, :json) }
        lines << Highlight::Line.new
      end
      lines
    end

    private def form_detail_lines(fields : Array(FormData::Field)) : Array(Highlight::Line)
      lines = [derived_header(Gori.plural(fields.size, "field"))]
      lines << Highlight::Line.new
      fields.each do |f|
        break if lines.size >= DERIVED_LINE_CAP
        lines << form_field_line(f)
      end
      lines
    end

    # One "name = value" row; a `?` tags a query-string param, and a multipart
    # file/binary part shows its note in place of an inline value.
    private def form_field_line(f : FormData::Field) : Highlight::Line
      tag = f.source == :query ? "?" : " "
      note = f.note
      [
        Highlight::Span.new("#{tag} #{f.name.scrub}", Theme.syn_string),
        Highlight::Span.new(" = ", Theme.muted),
        Highlight::Span.new(note ? "(#{note})" : f.value.scrub, note ? Theme.yellow : Theme.text),
      ] of Highlight::Span
    end
  end
end
