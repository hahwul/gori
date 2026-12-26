require "./screen"
require "./line_edit"
require "./theme"
require "./frame"
require "./query_suggest"
require "./suggest_popup"
require "./traffic_empty_state"
require "../settings"
require "../store"
require "../ql"
require "../hotkeys"
require "../scope"
require "../sitemap" # the host→path tree model + builder (URI normalisation lives there now)
require "../js_refs"
require "../page_routes"
require "./viewport"
require "./params_view"
require "./project_marks"

module Gori::Tui
  # The Sitemap tab: a host → path tree built from captured flows. The tree is literal —
  # every distinct segment is its own node — and `g` folds the noise on top of it: opaque
  # ids into `{uuid}`/`{hex}`/`{date}` and long numeric runs into `[1, 2, 3 … +N]`, both
  # WRAPPING their children rather than rewriting any path. Helps answer "what does this
  # app do". Navigate with ↑/↓, expand/collapse with →/←/Enter.
  class SitemapView
    include QueryBarPopup # the `/` bar: edits, ⌃/⌥←→ word motion, Home/End, Delete, ⌥⌫, `↓` dropdown
    # The tree node + pure builder live in `Gori::Sitemap` (shared with the headless
    # `gori run sitemap`); this view layers scope markers, path-tag editing, and
    # rendering on top. The alias keeps the rest of this file reading as `Node`.
    alias Node = Gori::Sitemap::Node

    # What a cross-surface action resolves a row to: the endpoint by its BARE host, plus the
    # origin the row stands for, so the flow lookup behind it stays on that scheme and port
    # (`Store#representative_flow_id`) instead of opening the same path on another one.
    alias Endpoint = NamedTuple(host: String, method: String, target: String, origin: Sitemap::Origin?)

    # A flattened tree row. `guides` is a bitmask: bit L set ⇒ a vertical `│` tree-guide
    # is drawn at ancestor level L (its branch continues below this row). Built once per
    # tree/expand change in `collect`, not re-walked per frame. `root` is the depth-0 node this
    # row hangs under — stamped during the flatten so nothing has to walk back up the row list
    # to find it (the mark predicate needs it on every drawn row).
    #
    # A root is an ORIGIN (#1371), so the row's two host readings are kept apart: `key` (the
    # root's `scheme://host:port` label) is its IDENTITY — marks, the selection anchor and the
    # expand state, where `:19021/x` and `:19022/x` are two rows — and `root.host` (the bare
    # host) is what a host-keyed question takes: a tag, a scope rule, a flow lookup.
    #
    # A COMPACT row (VS Code's compact folders) is a single-child folder chain drawn as one
    # line: `segments` holds every label on it, and `node` is the chain's DEEPEST node, so
    # expand/collapse, marks, tags and every path-taking action read the full path off it
    # exactly as on an ordinary row. `depth` is the chain's first node's. nil on a plain row.
    private record VisibleRow, node : Node, depth : Int32, guides : UInt64, root : Node,
      segments : Array(String)? = nil do
      def key : String
        root.label
      end
    end

    # The QL fields meaningful for the endpoint tree. The same `/` query language History
    # takes, plus `tag:` — a Sitemap field (`Sitemap.split_tag_terms`, not the shared QL) that
    # filters the tree by a node's path memo.
    #
    # Written out rather than read from `QL::FIELDS` (which History's own list now IS), and
    # deliberately: this is a CURATED subset. `tag:` is not in QL at all, and `url:`/`stub:`/
    # `reqsize:`/`respsize:` are dropped because a tree node is a path, not an exchange —
    # every term here still COMPILES through QL, this list only decides what Tab offers.
    # Anything added to `QL::FIELDS` is therefore usable here the moment it exists; it just
    # is not suggested until someone decides it reads well against a tree.
    # `resp.body`/`resp.header` are offered and their request twins are not, which is the same
    # curation rule the paragraph above states rather than an omission: a tree node groups the
    # exchanges under one path, and "did the server ever send this here" is a question about that
    # group, where the request side is a property of one call within it. Both still compile.
    QL_FIELDS = %w[host path method status scheme proto body header resp.body resp.header size dur tag]
    # Discoverability hints for the filter. GENERATED from the pool and the grammar's operator
    # list (`QuerySuggest`) rather than written out — as prose these drifted from `QL_FIELDS` and
    # never mentioned `-term` at all. `tag:` is appended because it is this surface's own field
    # and the shared sample cannot know about it.
    QUERY_HINT = QuerySuggest.cold_hint(["tag"] + QL::HINT_FIELDS, help_key: true)
    # The highlighter's field vocabulary: everything QL ACCEPTS (a superset of `QL_FIELDS`, which
    # is only what Tab offers here) plus this surface's own `tag:`, which QL knows nothing about
    # because `partition` pulls it out before the query ever reaches the parser.
    QL_KNOWN = ->(f : String, op : Char) { (f == "tag" && op == ':') || QL.known_field?(f, regex: op == '~') }
    # QL's names plus this bar's own `tag`, which every question below has to know about:
    # without it `tagg:prod` gets no suggestion and `tagg:8080` is read as an authority, so the
    # one field this surface adds is the one field it could never diagnose a typo of.
    CANDIDATE_FIELDS = QL::CANDIDATE_FIELDS + ["tag"]
    # The shape half of the pair (`FilterAst.field_shaped?`), with `tag` folded in the same way
    # — and asked WITHOUT the operator, for the reason `QL::FIELD_SHAPED` gives.
    QL_SHAPED = ->(f : String, _op : Char, v : String) do
      known = f == "tag" || QL.known_field?(f)
      FilterAst.field_shaped?(f, v, known, QL::SIDE_PREFIXES) { FilterAst.suggest(f, CANDIDATE_FIELDS) }
    end
    # The editing bar's label — a constant because `render_query_popup` lines the dropdown up
    # under the token, which means knowing how far the query text is indented.
    QUERY_PREFIX = "filter › "

    # QL's help plus this surface's own field, which the shared table cannot know about because
    # `tag:` never reaches the parser (`FilterAst.partition` pulls it out first). The tag line
    # names the menu row that sets it through the registry: it once said `T` while Tag path
    # was `m` (#1274).
    def self.ql_help(registry : Verb::Registry?) : Proc(String, String?)
      tag = Hotkeys.expand_menu_paths(registry, "path memo on this node — set with {space:sitemap.tag}")
      ->(f : String) : String? { f == "tag" ? tag : QL.field_help(f) }
    end

    # Right-aligned column widths: path memo sits left of the method/aside cluster.
    TAG_COL_W     = 16
    METHODS_COL_W =  8
    COL_GAP       =  1 # minimum blank column between tag text and methods/aside

    # The aside on a path captured JavaScript references and no request reached (#1243).
    JS_ASIDE = "js"

    # The aside on a page a client was on and no captured request fetched (`PageRoutes`). Not
    # "page": every HTML document in the tree is one.
    ROUTE_ASIDE = "route"

    # Before the count of a host whose pages nothing names (`Store#unseen_screens`).
    UNSEEN_ASIDE = "screens need DOM hooks"
    UNSEEN_GAP   = 3 # columns between the two, or they read as one sentence

    # The node a document's hash routes hang from (`PageRoutes.reported`).
    HASH_ROOTS = {"#", "#!"}

    getter? loaded : Bool

    # Whether gori's script goes into the pages of a host: what its `UNSEEN_ASIDE` asks for is done then.
    property hooked : Proc(String, Bool)? = nil
    @unseen : Set({String, String, Int32})? = nil

    def initialize
      @ql_help = SitemapView.ql_help(nil)
      @hosts = [] of Node
      @selected = 0
      @scroll = 0
      @loaded = false
      # Flattened rows (node, depth, tree-guide bitmask), rebuilt only when the tree or
      # its expand state changes — not re-walked on every render frame.
      @visible_cache = nil.as(Array(VisibleRow)?)
      # Whether the Scope has any rules — gates the scope markers/dimming on host rows
      # (stamped each reload so render needn't touch the mutex-guarded Scope).
      @scope_configured = false
      # QL filter bar (mirrors HistoryView): the Scope lens + a `/` query are AND-ed
      # into the one filter that builds the tree.
      @scope = nil.as(Scope?)
      # The hide-static lens (#1239), shared with History: one project key, set by the Runner's
      # toggle and read by SitemapController on open.
      @hide_static = false
      @no_flows = false # the project holds no flows at all (see `fetch_reload`)
      @query = ""
      @querying = false
      @qcx = 0                      # caret position within @query
      @preedit = ""                 # IME composition, drawn at the caret
      @query_note = nil.as(String?) # why an active filter is empty when its QL residual is INVALID
      # The `↓` completion dropdown. Closed until asked for — see `SuggestPopup`.
      @popup = SuggestPopup.new
      # Numeric-sequence folding (Feature: path-param explosion). On by default; `g`
      # toggles it for the rare case of wanting every literal id.
      @grouping = true
      # Query-string folding — a SEPARATE axis from `g` (see Sitemap.fold_queries!): the
      # variants of one path collapse onto it, so a fuzzed /search does not contribute one
      # row per payload. On by default; ⇧G toggles it for the rare case of wanting to READ
      # the query strings in the tree instead of expanding the fold.
      @fold_query = true
      # Endpoints captured JavaScript references (#1243): attached to the tree from what a scan
      # stored, the never-requested ones as their own dimmed rows. On by default, which draws
      # nothing until a scan has run (`sitemap.js-scan`); `sitemap.toggle-js-refs` hides them.
      @js_refs = true
      # Tag editor — a one-line text sub-mode (mirrors the QL `/` bar) that edits the
      # selected node's path memo. The controller persists @tag_buffer on commit.
      @tagging = false
      @tag_buffer = ""
      @tag_cx = 0
      @tag_preedit = ""
      # The (origin key, path) pairs the open editor targets, PINNED at start_tag — the marks if
      # any were set, else the cursor row. Pinned rather than re-derived so a mid-edit
      # rebuild (a data_version poll under live capture) can't retarget the commit.
      @tag_targets = [] of {String, String}
      # Multi-select marks, keyed by the durable (origin key, path) address rather than a row
      # index: the tree is rebuilt from the store ~1.3x/sec under capture, so an index-keyed
      # mark would silently retarget on the next poll. A mark whose node is currently
      # collapsed or filtered out stays marked (marked_hidden_count reports it); a mark whose
      # path is gone simply fails to resolve at the verb. Mirrors History's model (#442).
      @marks = Marks({String, String}).new
      # Root label → origin, for the mark keys (see `origin_for`).
      @origins = {} of String => Sitemap::Origin
    end

    # Inject the Scope lens so the tree honours it AND the bar can show its state
    # (the scope chip). Mirrors HistoryController wiring the same Scope into its view.
    def set_scope(scope : Scope) : Nil
      @scope = scope
    end

    # The registry the query dropdown reads menu letters from (`SitemapView.ql_help`).
    def set_registry(registry : Verb::Registry) : Nil
      @registry = registry
      @ql_help = SitemapView.ql_help(registry)
    end

    # The registry the hints read menu letters from; nil until `#set_registry`.
    @registry : Verb::Registry? = nil

    def set_hide_static(hide : Bool) : Nil
      @hide_static = hide
    end

    def hide_static? : Bool
      @hide_static
    end

    # Rebuild the tree from the store. Selection, scroll, and manual expand/collapse
    # are re-anchored by durable (host, path) keys so a data_version poll under live
    # capture does not jump the cursor to the top host every ~750ms.
    #
    # A FULL rebuild, deliberately, and measured before leaving it that way: the whole path —
    # `sitemap_origin_entries` (DISTINCT, capped at `Store::SITEMAP_MAX`), `Sitemap.build`, the
    # two fold passes, tag stamping, expand-depth, the endpoint counts and the flatten — ran in
    # ~6.4 ms at 100k flows with the tree at its 10k-endpoint cap. Against the 750 ms
    # data_version cadence, and only while this tab is ACTIVE (`@tabs[@active_tab]` in
    # Runner#apply_external_change), that is under 1% of a core. An incremental rebuild would
    # trade that for cache-invalidation state across build, folding, tagging and expansion —
    # the four things whose interaction the anchoring above already has to get right.
    #
    # Most of that is the DISTINCT query, which scales with the FLOW table rather than the
    # capped tree, so the number to watch is retention. Keying the roots on the origin (#1371)
    # widened it from (host, method, target) to five columns of the same covering index:
    # `bench/store_bench.cr` at 100k flows reads 4.5 ms for the old query and 6.6 ms for this
    # one — about 2 ms more per reload, which keeps it near 1% of a core. Re-measure before
    # assuming it still holds if the retention default moves.
    def reload(store : Store) : Nil
      plan = prepare_reload || return
      entries, tags, no_flows, js, routes = fetch_reload(store, plan)
      apply_reload(entries, tags, plan, no_flows, js, routes)
    end

    # The store half of a reload, as three steps, so the `/` bar can run the middle one on a
    # worker fiber (`SitemapController#request_reload`, the History #967 shape): `prepare`
    # compiles the query on the main fiber and answers nil when it already settled the tree
    # (an invalid residual); `fetch` is the two reads and touches no view state; `apply`
    # builds the tree from what came back. `reload` is the three in a row, for every caller
    # that is not typing.
    # `js_refs` — attach the JavaScript references: the view's toggle, captured here so the
    # worker never reads view state, and off while a QL residual narrows the tree (a reference
    # is not a flow, so the query cannot judge it — see `JsRefs.attach!`). `tag:` terms keep
    # it on: they filter the built tree, reference nodes included.
    #
    # `untested` — keep only what no active tool has tested, by the same judgement as
    # `gori run sitemap --untested` (`Sitemap::Coverage`).
    #
    # `routes` — which pages no request fetched to attach (`PageRoutes.filter`): the ones the QL
    # residual matches, or none (nil) when it asks for more than an address. No toggle, since each
    # is a page a client really was on. `lenses` is `combined` without the residual.
    record ReloadPlan, positives : Array(String), negatives : Array(String), combined : QL::Filter,
      js_refs : Bool = false, untested : Bool = false, routes : PageRoutes::Filter? = nil, lenses : QL::Filter = QL::EMPTY

    # Whether a worker fetch is in flight — the empty-tree note says so instead of "no
    # endpoints match" while the previous tree stays up.
    property? searching : Bool = false

    def prepare_reload : ReloadPlan?
      # `tag:`/`-tag:` are the Sitemap's own (the shared QL has no tag column): split them
      # out, hand the residual to QL.parse, and apply the tag filter to the built tree.
      terms = Sitemap.split_tag_terms(@query)
      residual = terms.residual
      # `scope:` compiles here exactly as it does in History — this is the same QL over the same
      # flows, and the tree is built from what it returns. NOT the same question `--in-scope`
      # asks on this surface, which selects whole HOSTS via `host_in_scope?` (see
      # `cli/run/sitemap.cr`); a `scope:` term is per-FLOW, so a host can survive it with only
      # some of its endpoints. That is why the field is not in `QL_FIELDS` above — it compiles,
      # it just is not what Tab offers against a tree.
      lens = @scope.try(&.ql_lens)
      residual_filter = QL.parse(residual, scope: lens)
      @query_note = query_note_for(residual, residual_filter, lens)
      combined = flow_filter_of(residual, residual_filter)
      # A non-blank QL residual that compiles to EMPTY means every QL term was invalid
      # (typo'd field, bad numeric, unterminated value). Mirror HistoryView / MCP / CLI:
      # reject it (empty tree + a note) rather than fall through to a match-all search
      # that shows the WHOLE sitemap behind an "active" filter. A tag-only query has a
      # blank residual, so reject_empty? is false and the tag filter still applies below.
      unless combined
        @hosts = [] of Node
        @visible_cache = nil
        @selected = 0
        @scroll = 0
        @loaded = true
        return
      end
      ReloadPlan.new(terms.positives, terms.negatives, combined, @js_refs && !residual_has_terms?(residual), @untested,
        PageRoutes.filter(residual, @scope), flow_filter_of("", QL::EMPTY) || QL::EMPTY)
    end

    # The flow filter a query's QL half compiles to — the scope lens, the hide-static lens AND the
    # residual — or nil
    # when a non-blank residual compiled to nothing. ONE home for both readers of it: the tree
    # (`prepare_reload`) and the Params sub-tab (`params_filter`), which must scan the flow set
    # this tree is built from.
    private def flow_filter_of(residual : String, residual_filter : QL::Filter) : QL::Filter?
      return nil if residual_has_terms?(residual) && QL.reject_empty?(residual, residual_filter)
      combined = QL.and(@scope.try(&.filter) || QL::EMPTY, residual_filter)
      @hide_static ? QL.and(combined, QL.hide_static) : combined
    end

    # What `fetch_reload` hands `apply_reload`: the endpoints, the tags, whether the project
    # holds no flows at all, the JavaScript references (empty with the toggle off) and the pages
    # no request fetched.
    alias Fetched = {Array(Store::SitemapOriginEntry), Hash({String, String}, String), Bool, Array(Store::JsRefNode), PageRoutes::Picked?}

    # Reads only — safe off the main fiber. `control` lets the caller cancel a superseded read.
    #
    # The third value is History's `no_flows`, asked only when the tree came back empty (one
    # rowid seek): with a standing lens on, an empty tree is either "the lens hid everything" or
    # "there is nothing", and only the second may show the traffic empty state (#1239).
    def fetch_reload(store : Store, plan : ReloadPlan,
                     control : Store::QueryControl? = nil) : Fetched
      entries = store.sitemap_origin_entries(plan.combined, control: control)
      cut = entries.size >= Store::SITEMAP_MAX
      js = plan.js_refs ? store.js_ref_nodes[0] : [] of Store::JsRefNode
      if plan.untested
        coverage = Sitemap::Coverage.load(store)
        gone = coverage.reject_tested!(entries)
        js = Sitemap::Coverage.untested_refs(js, gone)
      end
      routes = plan.routes.try do |filter|
        PageRoutes.pick(store, filter, entries, plan.lenses, cut: cut, scope: @scope.try { |s| s if s.active? },
          untested: coverage, control: control)
      end
      {entries, store.sitemap_tags, entries.empty? && store.recent_flows(1).empty?, js, routes}
    end

    def apply_reload(entries : Array(Store::SitemapOriginEntry), tags : Hash({String, String}, String), plan : ReloadPlan,
                     no_flows : Bool = false, js : Array(Store::JsRefNode) = [] of Store::JsRefNode,
                     routes : PageRoutes::Picked? = nil) : Nil
      @no_flows = no_flows
      prev_sel = selection_anchor
      prev_scroll = @scroll
      prev_expand = collect_expand_state
      @hosts = Sitemap.build(entries)
      # Right after the build, before tags and every fold — the order `collect_sitemap` (the
      # CLI) keeps too. With the scope lens on a reference is filtered by it here: the SQL lens
      # the entries came through never saw it, because a reference is not a flow. A page route is
      # not one either, and `PageRoutes.pick` did it.
      PageRoutes.attach!(@hosts, routes) if routes
      @unseen = routes.try(&.unseen)
      unless js.empty? # `fetch_reload` reads none with the toggle off
        JsRefs.attach!(@hosts, js, @scope, lens: @scope.try(&.active?) == true)
      end
      # After the attach, which can grow an unrequested ORIGIN root: remembered before it, such a
      # root drew and could be marked but named no host, so its tag commit was refused and the
      # export dropped it.
      remember_origins
      Sitemap.stamp_tags!(@hosts, tags)
      Sitemap.filter_by_tags!(@hosts, plan.positives, plan.negatives)
      if @grouping
        # Opaque ids first, then numeric runs — the two passes partition the children.
        @hosts.each { |h| Sitemap.fold_templates!(h) }
        @hosts.each { |h| Sitemap.group_sequences!(h) }
      end
      # Queries LAST and on their own flag: the id passes above then see the literal children
      # they always did, so `g` keeps meaning exactly what it meant.
      @hosts.each { |h| Sitemap.fold_queries!(h) } if @fold_query
      # settings:layout Sitemap expand depth seeds NEW nodes; prior session expand
      # overrides are re-applied below for keys that still exist.
      Sitemap.apply_expand_depth!(@hosts, Settings.sitemap_expand_depth)
      reapply_expand_state(prev_expand)
      # Stamp host-level scope state + endpoint counts on the FINAL tree, so the render
      # loop is a pure read (no per-frame Scope mutex hits). host_in_scope?/configured?
      # evaluate the rules regardless of the `s` enabled flag, so targets are marked even
      # with the lens off (all traffic shown).
      @scope_configured = @scope.try(&.configured?) == true
      @hosts.each do |h|
        # The BARE host: a host rule carries no scheme or port, and the label is the origin.
        h.in_scope = @scope_configured && (@scope.try(&.host_in_scope?(h.host)) == true)
        h.endpoints = Sitemap.endpoint_count(h)
      end
      @visible_cache = nil
      rows = visible_rows
      # Exact row, else the fold that swallowed it, else the top.
      @selected = index_of_target(rows, prev_sel) || index_of_enclosing_fold(rows, prev_sel) ||
                  index_of_compact_row(rows, prev_sel) || 0
      @selected = @selected.clamp(0, {rows.size - 1, 0}.max)
      @scroll = prev_scroll.clamp(0, {rows.size - 1, 0}.max)
      @loaded = true
    end

    # The reload-stable identity of a node: its path, or — for a synthetic fold, which has
    # no path — its fold_key. nil only for a fold that somehow carries no parent.
    private def expand_key(node : Node) : String?
      node.grouped ? node.fold_key : node.path
    end

    # Snapshot expanded? for every non-leaf node keyed by (host, expand_key).
    private def collect_expand_state : Hash({String, String}, Bool)
      state = {} of {String, String} => Bool
      # Iterative via Sitemap.post_order: the recursion these two walks used to do spent one
      # frame per tree level and overflowed the native stack (SIGSEGV) on a single
      # pathologically deep captured/imported path. Both visit every node independently, so
      # post-order vs pre-order makes no difference to the result.
      @hosts.each do |h|
        host = h.label
        # A fold is KEYED, not skipped. apply_expand_depth! re-collapses every fold on every
        # reload (~1.3x/sec during capture), so without a durable key a fold the user opened
        # could never stay open — and with id folding that means whole subtrees are unreadable.
        Sitemap.post_order(h) do |n|
          if (k = expand_key(n)) && !n.leaf?
            state[{host, k}] = n.expanded
          end
        end
      end
      state
    end

    private def reapply_expand_state(prev : Hash({String, String}, Bool)) : Nil
      return if prev.empty?
      @hosts.each do |h|
        host = h.label
        Sitemap.post_order(h) do |n|
          if (k = expand_key(n)) && !n.leaf?
            key = {host, k}
            n.expanded = prev[key] if prev.has_key?(key)
          end
        end
      end
    end

    # Index of the row whose (host, expand_key) matches `target`, or nil if gone. Folds
    # match too — parking the cursor on a `{uuid}` row must survive the next poll.
    private def index_of_target(rows : Array(VisibleRow), target : {String, String}?) : Int32?
      return nil unless target
      want_host, want_key = target
      rows.each_with_index do |row, i|
        next unless (k = expand_key(row.node)) && k == want_key
        return i if row.key == want_host
      end
      nil
    end

    # The previously selected row can vanish because a NEW sibling pushed its class over
    # the fold threshold and swallowed it into a collapsed fold. Land on that fold instead
    # of teleporting to row 0 — at the id-fold threshold this fires on ordinary browsing.
    private def index_of_enclosing_fold(rows : Array(VisibleRow), target : {String, String}?) : Int32?
      return nil unless target
      want_host, want_path = target
      return nil if want_path.empty? || want_path.includes?(Sitemap::FOLD_SEP)
      rows.each_with_index do |row, i|
        # Ask which fold actually SWALLOWED this row, rather than which folds share its
        # parent. A parent commonly holds both an id fold and a numeric fold, and
        # `fold_templates!` appends before `group_sequences!` does — so matching on the
        # parent alone landed the cursor on the {hex} fold when a numeric run collapsed.
        next unless row.node.grouped && row.node.children.any? { |c| encloses?(c.path, want_path) }
        return i if row.key == want_host
      end
      nil
    end

    # Is `want` the folded node itself, or something beneath it? (Prefix-compared without
    # building a "#{path}/" string per candidate — this runs per row on every reload.)
    # The previously selected folder can also vanish into a COMPACT row when a sibling went
    # away (a filter, the scope lens, a prune): land on the row whose chain now holds it.
    private def index_of_compact_row(rows : Array(VisibleRow), target : {String, String}?) : Int32?
      return nil unless target
      want_host, want_path = target
      rows.index { |row| row.segments && row.key == want_host && encloses?(want_path, row.node.path) }
    end

    private def encloses?(path : String, want : String) : Bool
      return true if path == want
      want.starts_with?(path) && want[path.size]? == '/'
    end

    # --- tags: filter (stamping and pruning live in Gori::Sitemap) -----------

    # A short note explaining a filter that matches nothing because its QL residual is
    # INVALID (vs a valid filter that genuinely has no matches) — surfaced in the
    # empty-state so a typo'd status:/dur:/size: or a broken body~[regex isn't misread
    # as "no endpoints". Operates on the residual (tag: terms are handled separately).
    private def query_note_for(residual : String, filter : QL::Filter,
                               lens : QL::ScopeLens?) : String?
      return nil if residual.blank?
      if residual_has_terms?(residual) && QL.reject_empty?(residual, filter)
        return QL.reject_empty_reason(residual, scope: lens) || "invalid filter — no valid terms"
      end
      bad = QL.invalid_regex_terms(residual)
      return "invalid regex in #{bad.first}" unless bad.empty?
      # Same note History carries, and for the same reason it carries the unknown-field one:
      # a typo free-texts, matches nothing, and reads exactly like an empty sitemap.
      if u = FilterAst.unknown_field(residual, FilterAst::SEPS_FIELD_REGEX, QL_KNOWN,
           QL::SIDE_PREFIXES, CANDIDATE_FIELDS)
        return FilterAst.unknown_field_note(u)
      end
      # The bar as typed, not the residual: `FilterAst.partition` rejoins what is left with
      # spaces, so the words either side of a `tag:` would read as one run.
      if hint = QL.query_hint(@query, {"tag"})
        return hint
      end
      # Same note History carries, for the same reason: an empty tree cannot say WHY it is empty.
      return "no scope rules — nothing is in scope" if QL.uses_scope?(residual) && !lens.try(&.configured?)
      if hint = QL.bare_word_hint(residual)
        return hint
      end
      return static_hidden_note if @hide_static
      nil
    end

    # History's note, pointing at the one door this tab has: the space menu (no `v` picker here),
    # spelled from the registry (`Hotkeys.menu_chip`, #1295).
    private def static_hidden_note : String
      "static assets hidden — #{static_chip} shows them"
    end

    # `␣Zs`: Display…'s static-assets row, the way back from the hide-static lens.
    private def static_chip : String
      Hotkeys.menu_chip(@registry, "sitemap.toggle-static")
    end

    # `tag:` terms are cut and matched by the engine (`Sitemap.split_tag_terms`,
    # `Sitemap.filter_by_tags!`) that `gori run sitemap` and MCP `list_sitemap` read the same
    # query through; this view only keeps the residual's own questions.
    private def residual_has_terms?(residual : String) : Bool
      Sitemap.residual_terms?(residual)
    end

    def move(delta : Int32) : Nil
      rows = visible_rows
      return if rows.empty?
      @selected = (@selected + delta).clamp(0, rows.size - 1)
    end

    # At the first (top) node — lets the Runner pop focus to the tab bar on ↑.
    def at_top? : Bool
      @selected == 0
    end

    def toggle : Nil
      node = selected_node
      return unless node && !node.leaf?
      node.expanded = !node.expanded
      @visible_cache = nil # expand state changed → re-flatten next render
    end

    def expand : Nil
      node = selected_node
      return unless node && !node.leaf?
      node.expanded = true
      @visible_cache = nil
    end

    # Whether id folding is on (shown in the bar / used by the `g` toggle).
    def grouping? : Bool
      @grouping
    end

    # `g` — toggle id folding (both passes). The caller reloads to rebuild the tree.
    def toggle_grouping : Nil
      @grouping = !@grouping
    end

    # Whether query-string folding is on (shown in the toast / used by the ⇧G toggle).
    def js_refs? : Bool
      @js_refs
    end

    def toggle_js_refs : Nil
      @js_refs = !@js_refs
    end

    @untested = false

    def untested? : Bool
      @untested
    end

    def toggle_untested : Nil
      @untested = !@untested
    end

    # The JavaScript reference under the cursor when the row is ONLY that — a path no request
    # reached — for `o` (open where it was read) and `r` (a bare GET in Repeater). nil on a row
    # with captured traffic, which those keys already serve from the flow.
    def selected_js_ref : {host: String, path: String, origin: Sitemap::Origin?}?
      return nil unless row = visible_rows[@selected]?
      node = row.node
      return nil if row.depth == 0 || node.grouped || !node.js_only? || node.route
      {host: row.root.host, path: node.path, origin: row.root.origin}
    end

    # The page under the cursor when a client was on it and no captured request fetched it: `o`
    # opens the newest request it sent, `r` writes a bare GET for it. It answers before
    # `selected_js_ref`, since being there says more than being named. A fold answers with the first
    # page it holds, as `selected_endpoint` does with a captured request, which it prefers unless
    # every value of the fold is such a page.
    def selected_route : PageRoutes::Route?
      return nil unless node = selected_node
      return node.route unless node.grouped
      first_route(node) if route_fold?(node) || !first_endpoint(node)
    end

    def fold_query? : Bool
      @fold_query
    end

    # ⇧G — toggle query folding. The caller reloads to rebuild the tree.
    def toggle_fold_query : Nil
      @fold_query = !@fold_query
    end

    # Collapses the selected node; returns false if there was nothing to collapse
    # (so the caller can move focus out to the sidebar).
    def collapse : Bool
      node = selected_node
      if node && !node.leaf? && node.expanded
        node.expanded = false
        @visible_cache = nil
        true
      else
        false
      end
    end

    # --- QL filter bar (mirrors HistoryView) ---------------------------------

    def querying? : Bool
      @querying
    end

    # The committed filter text. HistoryView and InterceptView have carried this since they
    # were written; this bar simply never had a reader outside itself until `ql_help_key?`
    # needed to ask whether it was empty. Same name as its two siblings on purpose.
    def query : String
      @query
    end

    # True when the tree is a filtered subset (a `/` query, the Scope lens, the hide-static
    # lens or Untested only is on).
    def filtering? : Bool
      !@query.blank? || (@scope.try(&.active?) == true) || @hide_static || @untested
    end

    # `QueryBarEdit`'s hook. The tree reloads on the controller's debounce, not here.
    def query_edited : Nil
      sync_popup
    end

    # `QueryBarEdit`'s hook. A `LineEdit` action leaves the dropdown as it was; only a typed
    # character re-syncs it.
    def query_line_edited(action : Symbol) : Nil
    end

    def set_preedit(text : String) : Nil
      @preedit = text
    end

    # Field-name suggestions for the token under the cursor (values aren't suggested
    # — the tree's useful axes are host/path/method, which are open-ended).
    def query_suggestions : Array(String)
      token = current_token
      return [] of String if token.empty?
      fields = token.includes?(':') ? [] of String : QL_FIELDS.select(&.starts_with?(token.downcase)).map { |f| "#{f}:" }
      # `token_at` rather than the raw token: an operator candidate splices over the whole span,
      # so it has to carry any `(` the way the field candidates above would need to. (This bar's
      # own tokenizer does not peel punctuation — see `query_token_span` — which is a separate
      # gap; going through the shared cursor here at least keeps the operators honest.)
      QuerySuggest.with_operators(fields, FilterAst.token_at(@query, @qcx))
    end

    private def current_token : String
      s, e = query_token_span
      @query[s...e]
    end

    # `QueryBarEdit`'s hook: this bar completes over the space-delimited word, not the QL cursor.
    private def query_token_span : {Int32, Int32}
      s = @qcx
      while s > 0 && @query[s - 1] != ' '
        s -= 1
      end
      e = @qcx
      while e < @query.size && @query[e] != ' '
        e += 1
      end
      {s, e}
    end

    # --- tag editor (a one-line text sub-mode; mirrors the QL `/` bar) --------

    def tagging? : Bool
      @tagging
    end

    # Open the tag editor over the target set — the marks if any are set, else the selected
    # node — seeding the buffer from the PRIMARY target's current memo. Returns false when
    # there is nothing taggable (a fold under the cursor with nothing marked / empty tree),
    # so the controller can toast instead.
    def start_tag(cursor_only : Bool = false) : Bool
      targets = if cursor_only
                  resolve_target.try { |k| [k] } || [] of {String, String}
                else
                  target_keys
                end
      return false if targets.empty?
      @tag_targets = targets # pinned NOW, before any reload can retarget the selection
      @tagging = true
      @tag_buffer = node_index[primary_tag_target(targets)]?.try(&.tag) || ""
      @tag_cx = @tag_buffer.size
      @tag_undo.clear
      @tag_preedit = ""
      true
    end

    # Which target's memo seeds the buffer. The cursor row wins when it is itself a target
    # (it is the row you were looking at); otherwise the first in tree order, which is stable
    # under every filter and expand state. Mirrors History's primary_target_id.
    private def primary_tag_target(targets : Array({String, String})) : {String, String}
      cur = resolve_target
      cur && targets.includes?(cur) ? cur : targets.first
    end

    def cancel_tag : Nil
      @tagging = false
      @tag_buffer = ""
      @tag_cx = 0
      @tag_preedit = ""
      @tag_targets = [] of {String, String}
    end

    # Apply the committed memo in place (blank clears it) and exit the editor. No re-derive —
    # the tree structure is unchanged, so the selection stays put and draw_row reads the fresh
    # tags live. Each target is looked up by its (host, path) key rather than off the cursor,
    # so a mid-edit reload that moved the selection (or a set of marks the cursor was never
    # on) still stamps the right nodes; a key the tree no longer holds is skipped and picked
    # up by the next reload from the store.
    #
    # `committed` is which of the pinned targets the STORE actually took, and it is an
    # argument rather than an assumption: `Store#set_sitemap_tag` answers whether the write
    # landed, and stamping a refused one paints a memo that is on nobody's disk and that the
    # next reload silently takes back. Nil means "all of them", for a caller with nothing to
    # report.
    #
    # A tag is keyed on the BARE host (#1371), so the memo is stamped on the same path under
    # EVERY origin of that host, exactly as the next reload's `Sitemap.stamp_tags!` would —
    # stamping only the row that was edited left its sibling origins showing the old memo
    # until something else rebuilt the tree.
    def apply_tag(text : String, committed : Array({String, String})? = nil) : Nil
      value = text.blank? ? nil : text
      wanted = Set({String, String}).new
      (committed || @tag_targets).each do |(key, path)|
        tag_host(key).try { |host| wanted << {host, path} }
      end
      each_node { |node, root| node.tag = value if wanted.includes?({root.host, node.path}) }
      cancel_tag
    end

    def tag_buffer : String
      @tag_buffer
    end

    def tag_insert(ch : Char) : Nil
      @tag_buffer, @tag_cx = LineEdit.insert(ch, @tag_buffer, @tag_cx, @tag_undo)
    end

    # The caret keys, ⌫ and ^Z (`LineEdit.field_action`).
    def tag_edit(action : Symbol) : Nil
      @tag_buffer, @tag_cx = LineEdit.apply(action, @tag_buffer, @tag_cx, @tag_undo)
    end

    @tag_undo = LineUndo.new

    def set_tag_preedit(text : String) : Nil
      @tag_preedit = text
    end

    # The PINNED (host, path) set the open tag editor targets (captured at start_tag —
    # the marks if any were set, else the cursor row); empty when not tagging. The
    # controller persists the buffer to each of these, so a mid-edit reload can't
    # retarget the commit.
    def tag_targets : Array({String, String})
      @tagging ? @tag_targets : [] of {String, String}
    end

    # Selection-based (host, path) for the row currently under the cursor — the LIVE
    # target, used to seed the pin at start_tag and as the single-row fallback for
    # target_keys. Refuses a fold: a synthetic node has no path and is not taggable.
    def taggable_cursor? : Bool
      !resolve_target.nil?
    end

    private def resolve_target : {String, String}?
      visible_rows[@selected]?.try { |row| mark_key(row) }
    end

    # What selection is re-anchored on across a reload. Unlike resolve_target this DOES
    # resolve a fold (to its fold_key) — the cursor has to be able to rest on a `{uuid}`
    # row without being thrown back to the first host on the next poll.
    private def selection_anchor : {String, String}?
      return nil unless row = visible_rows[@selected]?
      return nil unless k = expand_key(row.node)
      {row.key, k}
    end

    # The selected endpoint's {host, method, target} for cross-surface actions (Send to
    # Repeater / Discover / Sequencer). GET-preferred method.
    #
    # A synthetic fold has no path of its own, so `prefer` decides what it resolves to:
    #   :descendant — the first real endpoint under it. Repeater and Sequencer need a
    #                 CONCRETE target; they look it up by exact equality on flows.target.
    #   :container  — the fold's parent path. Discover scans a SUBTREE, and on a `{uuid}`
    #                 row the user means "under /users", not "under this one uuid".
    # Both are identity on a normal node.
    def selected_endpoint(prefer : Symbol = :descendant) : Endpoint?
      return nil unless row = visible_rows[@selected]?
      root = row.root
      node = row.node
      if node.grouped
        if prefer == :container
          # A QUERY fold's own path IS the container ("/search" — Discover under the path,
          # not under everything beside it), and unlike an id fold it has one. Every other
          # fold resolves to its parent.
          parent = node.query_fold ? node.path : node.fold_parent
          return nil unless parent
          return {host: root.host, method: "GET", target: parent.empty? ? "/" : parent, origin: root.origin}
        end
        return nil unless node = first_endpoint(node)
      end
      endpoint_of(node, root)
    end

    # The flow filter this tree is built from — the scope lens AND the `/` query's QL half —
    # for the Params sub-tab, so the two sub-tabs answer about one flow set. `tag:` terms are
    # Sitemap-local (they filter the built tree, not flows) and have no flow reading, so they
    # are left out. nil when the residual is non-blank yet compiles to nothing: the tree is
    # empty for that reason, and a param scan of EVERY flow behind it would be the match-all
    # this view refuses in `prepare_reload`.
    def params_filter : QL::Filter?
      residual = Sitemap.split_tag_terms(@query).residual
      flow_filter_of(residual, QL.parse(residual, scope: @scope.try(&.ql_lens)))
    end

    # What the cursor row means to the Params sub-tab: a host row is the whole host, any
    # other row the ENDPOINT PATHS under it (query cut, as `ParamInventory` keys them). A set
    # and not a prefix, because a `{uuid}` fold's descendants share a parent the fold itself
    # does not name — and a prefix of "/users" would also take in /users-admin. The engine
    # still gets a covering prefix, so its flow cap counts this subtree, not the whole host.
    def selected_params_target : ParamsView::Target?
      return nil unless row = visible_rows[@selected]?
      root = row.root
      return ParamsView::Target.new(root.host, origin_paths(root), row.key, origin: root.origin) if row.depth == 0
      node = row.node
      paths = Set(String).new
      collect_endpoint_paths(node, paths)
      shown = if node.grouped && (parent = node.fold_parent)
                "#{parent}/#{node.label}"
              else
                Sitemap.path_part(node.path)
              end
      prefix = if node.grouped && !node.query_fold && (parent = node.fold_parent)
                 parent
               else
                 Sitemap.path_part(node.path)
               end
      ParamsView::Target.new(root.host, paths, "#{row.key}#{shown}", path_prefix: prefix, origin: root.origin)
    end

    # What `sitemap.export` (the OpenAPI export, #1241) covers: the marks if any are set, else
    # the cursor row read the way the Params sub-tab reads it (`selected_params_target`). As
    # origin → the endpoint paths wanted under it, nil for a whole origin (a host row), plus the
    # label a toast names it by. nil when the cursor sits on nothing. Keyed by ORIGIN (#1371):
    # a host row is one scheme and port, and exporting it must not pull in the others'.
    #
    # A marked row is its SUBTREE, as the cursor row is: marking `/api` and exporting means the
    # API under it. A mark the tree no longer holds drops out.
    private def cursor_export_targets : {Hash(Sitemap::Origin, Set(String)?), String}?
      t = selected_params_target || return nil
      return nil unless o = t.origin
      { {o => t.paths}, t.label }
    end

    def export_targets(cursor_only : Bool = false) : {Hash(Sitemap::Origin, Set(String)?), String}?
      return cursor_export_targets if cursor_only || @marks.empty?
      index = node_index
      out = {} of Sitemap::Origin => Set(String)?
      marked = 0
      marked_keys.each do |key|
        _, path = key
        next unless node = index[key]?
        next unless o = origin_for(key[0])
        marked += 1
        if path.empty? # a host row: the whole origin, whatever else under it was marked
          out[o] = origin_paths(node)
        elsif !out.has_key?(o) || (paths = out[o])
          set = paths || Set(String).new
          collect_endpoint_paths(node, set)
          out[o] = set
        end
      end
      return nil if out.empty?
      {out, "#{marked} marked path#{marked == 1 ? "" : "s"}"}
    end

    # What a host row stands for: nil for its whole origin. Under Untested only, the paths the
    # tree still shows — no flow filter says "untested", so nil would take the tested ones too.
    private def origin_paths(root : Node) : Set(String)?
      return nil unless @untested
      Set(String).new.tap { |paths| collect_endpoint_paths(root, paths) }
    end

    private def collect_endpoint_paths(node : Node, acc : Set(String)) : Nil
      acc << Sitemap.path_part(node.path) unless node.methods.empty? || node.path.empty?
      node.children.each { |c| collect_endpoint_paths(c, acc) }
    end

    # The cursor row's scope-rule seed — what "add THIS to the scope" means at this depth:
    #   host row (depth 0) → a `host` rule for the whole site
    #   path row           → a `string` rule on "host/path", because Scope has no path type.
    #                        A string rule is a substring of the same `scheme://host/target`
    #                        the SQL lens builds (QL::URL_EXPR_NO_PORT — the port-free half of
    #                        the split, which is the INCLUDE side a seed lands on), so
    #                        "example.com/api" covers the subtree under /api on any port.
    # A fold resolves to its CONTAINER ("/users", not one uuid child) — the same reading
    # `selected_endpoint(:container)` gives Discover, and the only one a scope prefix can mean.
    def selected_scope_seed : {match_type: String, pattern: String}?
      return nil unless row = visible_rows[@selected]?
      node = row.node
      # The BARE host throughout: a `host` rule has no scheme or port, and a `string` rule
      # matches the port-free url (see above) — the origin label would seed a dead rule.
      return {match_type: "host", pattern: row.root.host} if row.depth == 0
      # A QUERY fold seeds from its OWN path ("host/search"): it is a real path, unlike a
      # `{uuid}` row, so scoping it means scoping that endpoint rather than its whole parent.
      path = node.grouped && !node.query_fold ? node.fold_parent : node.path
      return nil unless path
      # A fold sitting directly under the host root has no container path to prefix with —
      # scoping it is scoping the host.
      # A rule is matched against requests, and none carries a hash route.
      path = PageRoutes.request_path(path) if derived?(node)
      return {match_type: "host", pattern: row.root.host} if path.empty?
      {match_type: "string", pattern: "#{row.root.host}#{path}"}
    end

    # The URL the cursor row stands for — its root's origin, plus the node's path below depth 0
    # (a fold: its container, as `selected_scope_seed` reads it) — for `y`. nil on an empty
    # tree, and on a fold with no container path.
    def selected_url : String?
      return nil unless row = visible_rows[@selected]?
      return row.key if row.depth == 0
      node = row.node
      if route = node.route
        return route.url # a hash route's node path is no URL
      end
      path = node.grouped && !node.query_fold ? node.fold_parent : node.path
      return nil unless path
      path = PageRoutes.address(path) if derived?(node)
      "#{row.key}#{path}"
    end

    # Whether no captured request reaches this row, a fold's values included. Only there can a `#`
    # in the path be a hash route: a captured target that holds one was sent with it.
    private def derived?(node : Node) : Bool
      node.unrequested? || (node.grouped && node.children.all?(&.unrequested?))
    end

    # The History filter that lists the captured requests under the cursor row: the host, plus
    # the path below depth 0 (a fold: its container, as `selected_url` reads it). The port joins
    # only when the tree holds the host on another one. nil on an empty tree, on a fold with no
    # container path, and on a row no request reached — except a page a client was on, or a fold
    # of them, which lists the requests sent from there.
    def selected_history_query : String?
      return nil unless row = visible_rows[@selected]?
      node, root = row.node, row.root
      return sent_query(node, root) if derived?(node) || of_routes?(node)
      path = node.grouped && !node.query_fold ? node.fold_parent : node.path
      return nil unless path
      terms = ["host:#{FilterAst.quote(root.host)}"]
      if port = root.origin.try(&.port)
        terms << "port:#{port}" if @hosts.any? { |h| h.host == root.host && h.origin.try(&.port) != port }
      end
      if path == "/" # as a substring it is every path there is
        terms << %(path~"^/([?]|$)")
      elsif !path.empty?
        terms << "path:#{FilterAst.quote(path)}"
      end
      terms.join(' ')
    end

    # A fold whose every value is a page no request fetched. The label, `o`, `r` and Show in
    # History all ask here, so the row acts as what it says it is. A request below one of its
    # values does not change that: the value itself was still never fetched.
    private def route_fold?(node : Node) : Bool
      node.grouped && !node.query_fold && node.children.all?(&.route)
    end

    private def of_routes?(node : Node) : Bool
      !node.route.nil? || route_fold?(node)
    end

    # The filter for a row no request reached.
    private def sent_query(node : Node, root : Node) : String?
      if route = node.route
        return sent_from_query(route)
      end
      sent_from_fold_query(node, root) if node.grouped
    end

    # The filter for the requests sent from `route`, or nil when gori captured none. The value has
    # to end where the page does: as a substring `/users/1` is `/users/12` too.
    private def sent_from_query(route : PageRoutes::Route) : String?
      referer_query(route.referer, "/?[?#\\s]") if route.flow_id
    end

    # The filter for the requests sent from the pages beside and in a fold of them, as `path:` on
    # its container is for a fold of captured paths.
    private def sent_from_fold_query(fold : Node, root : Node) : String?
      return nil unless (parent = fold.fold_parent) && (origin = root.origin)
      return nil unless sent_below?(fold)
      referer_query(Url.request_url(origin.scheme, origin.host, "#{parent}/", origin.port), "[^?#\\s]")
    end

    private def sent_below?(node : Node) : Bool
      node.children.any? { |c| c.route.try(&.flow_id) || sent_below?(c) }
    end

    private def referer_query(url : String, tail : String) : String
      literal = url.gsub(QL::REGEX_META) { |c| "\\#{c}" }
      "req.header~#{FilterAst.quote("(?im)^referer:\\s*#{literal}#{tail}")}"
    end

    # One node's {host, method, target}, GET-preferred. A node with no captured method of
    # its own (an intermediate folder, a host row) still yields a tuple — it just resolves
    # to no flow at the store, which is the same "no captured request for this path" the
    # cursor already reports. Shared by the cursor path and the marked-set batch, so a mark
    # can never resolve differently from pressing the same key on that row.
    private def endpoint_of(node : Node, root : Node) : Endpoint
      methods = node.methods
      method = methods.includes?("GET") ? "GET" : (methods.first? || "GET")
      {host: root.host, method: method, target: node.path, origin: root.origin}
    end

    # DFS for the first descendant carrying a method — a fold's stand-in for the actions
    # that need a real captured request behind the selection.
    private def first_endpoint(node : Node) : Node?
      node.children.each do |c|
        return c unless c.methods.empty?
        if found = first_endpoint(c)
          return found
        end
      end
      nil
    end

    # DFS for the first page below `node` that no request fetched.
    private def first_route(node : Node) : PageRoutes::Route?
      node.children.each do |c|
        found = c.route || first_route(c)
        return found if found
      end
      nil
    end

    # --- marks (multi-select, mirrors History #442) ---------------------------

    # A row's durable mark key, or nil when the row can't carry one. A synthetic fold is
    # refused for the same reason it can't be tagged (it is not a real path) AND because it
    # keeps `path` empty — exactly like its host node, so keying one would light the other up.
    private def mark_key(row : VisibleRow) : {String, String}?
      row.node.grouped ? nil : {row.key, row.node.path}
    end

    def mark_count : Int32
      @marks.size
    end

    # Marks that aren't on a visible row right now — collapsed under a folded ancestor,
    # filtered out, or gone from the tree. Surfaced next to the count so a set larger than
    # what's on screen is never a surprise.
    def marked_hidden_count : Int32
      return 0 if @marks.empty?
      visible = 0
      visible_rows.each { |r| visible += 1 if (k = mark_key(r)) && @marks.marked?(k) }
      @marks.size - visible
    end

    # Marks in TREE order — a full walk, not a visible_rows scan, so a mark under a
    # collapsed ancestor still places. Any mark the tree no longer holds is appended
    # (sorted) rather than dropped: it is still a legitimate tag target, and the Repeater
    # batch reports it as unresolved instead of silently shrinking the set.
    def marked_keys : Array({String, String})
      ordered = [] of {String, String}
      seen = Set({String, String}).new
      each_node do |node, root|
        k = {root.label, node.path}
        next unless @marks.marked?(k)
        next if seen.includes?(k) # a path is unique per host, so this is belt-and-braces
        ordered << k
        seen << k
      end
      ordered.concat(@marks.reject { |k| seen.includes?(k) }.sort!)
      ordered
    end

    # The marked rows as URLs, in tree order: what `selected_url` answers for one row.
    def marked_urls : Array(String)
      index = node_index
      marked_keys.map do |key|
        node = index[key]?
        node.try(&.route).try(&.url) || "#{key[0]}#{node.try(&.unrequested?) ? PageRoutes.address(key[1]) : key[1]}"
      end
    end

    # The marked rows that are a page no request fetched, in tree order: `r` writes a request for
    # one, so `target_endpoints` leaves it out.
    def marked_routes : Array(PageRoutes::Route)
      index = node_index
      marked_keys.compact_map { |key| index[key]?.try(&.route) }
    end

    # The effective target set every batch verb acts on: the marks if any are set, else the
    # cursor row. One rule, so a verb needs no notion of "batch mode". Empty when the cursor
    # sits on a fold with nothing marked — the same refusal `t` and the tag editor give.
    def target_keys : Array({String, String})
      return marked_keys unless @marks.empty?
      resolve_target.try { |k| [k] } || [] of {String, String}
    end

    # The endpoints behind `target_keys`, resolved through the CURRENT tree (so a collapsed
    # node still resolves). A key the tree no longer holds drops out — the caller compares
    # the size against target_keys to report the shortfall.
    def target_endpoints : Array(Endpoint)
      keys = target_keys
      return [] of Endpoint if keys.empty?
      roots = {} of String => Node
      @hosts.each { |h| roots[h.label] ||= h }
      index = node_index
      keys.compact_map do |key|
        next unless (node = index[key]?) && (root = roots[key[0]]?)
        endpoint_of(node, root) unless node.route
      end
    end

    # `origin_key` is a root's label (`VisibleRow#key`), not the bare host.
    def marked?(origin_key : String, path : String) : Bool
      @marks.marked?({origin_key, path})
    end

    # `t` — flip the mark on the cursor row, then step DOWN one row so a run of `t` marks
    # consecutive rows (a tree reads top-down; unlike History's list there is no live tail
    # to walk away from). The anchor lands on the row just toggled, so `t` then ⇧↓ extends
    # from it. Returns false when the cursor row can't carry a mark (a fold / empty tree),
    # so the caller can toast rather than look like a dropped keystroke.
    def toggle_mark : Bool
      return false unless row = visible_rows[@selected]?
      return false unless key = mark_key(row)
      @marks.toggle(key)
      # The view's own clamping move, NOT the controller's sitemap_move — that pops focus to
      # the sub-tab strip at the top row, which would eject you mid-gesture.
      move(1)
      true
    end

    # ⇧T — the list family's mark-all, on the tree. Marks every ENDPOINT the tree currently
    # SHOWS: the `/` filter and the open folds decide the set, exactly as History's ⇧T is
    # "every flow the current filter shows".
    #
    # `node.methods.empty?` is what makes this safe, and it is the objection this verb was
    # held back over: a host row and a folder row carry no method, so neither can be swept
    # into a batch beside the endpoints under them. A synthetic fold is refused a second
    # time by `mark_key`. Returns how many marks it ADDED, so the caller can say "nothing
    # to mark" rather than look like a dropped keystroke.
    def mark_all_visible : Int32
      before = @marks.size
      # A host or a folder is not a path to act on. No cursor: the anchor resets.
      @marks.mark_all(visible_rows.compact_map { |row| mark_key(row) unless row.node.methods.empty? })
      @marks.size - before
    end

    def clear_marks : Nil
      @marks.clear
    end

    # End a ⇧arrow range gesture AND hand back everything it marked — what letting go of ⇧
    # and pressing a plain arrow does in a GUI list, where the highlight collapses instead
    # of being left behind (#442 / af7e561). Only the gesture's own keys go:
    # `t` marks are deliberate, and dropping them too would put a discontiguous set out of
    # reach ("mark this one, skip three, mark that one"). Returns how many marks it gave
    # back, so the caller can say so rather than let a range vanish silently.
    def end_mark_gesture : Int32
      @marks.end_gesture
    end

    # ⇧↑/⇧↓ — extend a contiguous range from the anchor, the keyboard form of a GUI
    # shift+click. The anchor is re-seeded from the cursor whenever it can't be found on a
    # visible row, which is also what covers "the user collapsed the subtree the anchor was
    # in" — no special case for it. Fold rows inside the range are stepped over, not marked.
    def extend_marks(delta : Int32) : Nil
      rows = visible_rows
      return if rows.empty?
      anchor_idx = @marks.anchor.try { |a| index_of_mark(rows, a) }
      from = @selected
      move(delta)
      @marks.extend_range(anchor_idx, from, @selected) { |i| rows[i]?.try { |r| mark_key(r) } }
    end

    # Row index carrying mark key `key`, or nil when it isn't on screen (collapsed/filtered).
    private def index_of_mark(rows : Array(VisibleRow), key : {String, String}) : Int32?
      rows.index { |r| mark_key(r) == key }
    end

    # (origin key, path) → Node over the whole CURRENT tree, folds excluded. Built on demand
    # by the batch verbs and the tag commit only — never per frame.
    private def node_index : Hash({String, String}, Node)
      index = {} of {String, String} => Node
      each_node { |node, root| index[{root.label, node.path}] ||= node }
      index
    end

    # Every real (non-fold) node with the root it hangs under, in tree order.
    private def each_node(& : Node, Node ->) : Nil
      stack = [] of {Node, Node}
      @hosts.reverse_each { |h| stack << {h, h} }
      while entry = stack.pop?
        node, root = entry
        yield node, root unless node.grouped
        node.children.reverse_each { |c| stack << {c, root} }
      end
    end

    # The origin a mark key's first half names — a root's label. Remembered across reloads for
    # as long as a mark holds it (`remember_origins`), so a tag commit or an export can still
    # name the bare host of a mark whose root a lens has hidden meanwhile. nil only for a label
    # this view never built.
    def origin_for(origin_key : String) : Sitemap::Origin?
      @origins[origin_key]?
    end

    # Re-seed `@origins` from the freshly built roots, keeping the entries the current marks
    # still point at — so the map is bounded by the tree plus the marks, never by the session.
    private def remember_origins : Nil
      fresh = {} of String => Sitemap::Origin
      @hosts.each { |h| h.origin.try { |o| fresh[h.label] ||= o } }
      # The marks, and the pinned targets of an open tag editor: a reload mid-edit that drops
      # the cursor row's root must not leave its commit without a host to write under.
      (@marks.to_a + @tag_targets).each do |(label, _)|
        next if fresh.has_key?(label)
        @origins[label]?.try { |o| fresh[label] = o }
      end
      @origins = fresh
    end

    # The bare host a mark key's origin stands for — what a tag (keyed on (host, path)) is
    # written under. nil for a label `origin_for` cannot name.
    def tag_host(origin_key : String) : String?
      origin_for(origin_key).try(&.host)
    end

    # The tree, then the `↓` dropdown OVER it. Split so the popup is drawn last unconditionally:
    # the body below returns early on several paths (no endpoints, the empty-state card), and a
    # dropdown that vanished exactly when the filter matched nothing would be missing from the
    # one moment an operator is most likely to be fixing a query. Mirrors HistoryView.
    @list_last_h = 0 # rows the last tree frame drew — the PgUp/PgDn step (list_page_rows)

    # One screenful of the tree, for PgUp/PgDn: last drawn rows minus two of overlap.
    def list_page_rows : Int32
      {@list_last_h - 2, 1}.max
    end

    def render(screen : Screen, rect : Rect, focused : Bool = true, *,
               listen : {String, Int32}? = nil, capturing : Bool = true) : Nil
      return if rect.empty?
      render_tree_body(screen, rect, focused, listen: listen, capturing: capturing)
      render_query_popup(screen, rect, list_top(rect), QUERY_PREFIX, @ql_help)
    end

    # Anchored below the column header's divider — never over it — and bounded by the tree,
    # which is the only region it may occlude.
    private def render_tree_body(screen : Screen, rect : Rect, focused : Bool = true, *,
                                 listen : {String, Int32}? = nil, capturing : Bool = true) : Nil
      render_ql_bar(screen, rect)
      hdr_y = rect.y + 1
      if @querying
        render_suggestions(screen, rect, hdr_y)
        hdr_y += 1
      end
      render_column_headers(screen, rect, hdr_y)
      Frame.inner_divider(screen, rect, hdr_y + 1, border: Frame.pane_border(focused))
      tree_top = hdr_y + 2
      tree = Rect.new(rect.x, tree_top, rect.w, {rect.bottom - tree_top, 0}.max)
      return if tree.h <= 0

      unless @loaded && !@hosts.empty?
        # A recovery hint mirrors Issues/Probe. The QL-clear cue only applies to a
        # real `/` query — a Scope-lens-only empty set isn't cleared with esc//.
        msg, hint =
          if @searching
            {"searching…", nil}
          elsif @no_flows && @query.blank?
            # Nothing captured, whatever lens is on — History's first branch, for its reason.
            TrafficEmptyState.render(screen, tree, variant: :sitemap, listen: listen, capturing: capturing)
            return
          elsif !@query.blank?
            # An INVALID QL residual (all terms bad, or a broken regex) reads as "no
            # endpoints match" unless we say why — @query_note distinguishes it.
            {@query_note || (@untested ? "no untested endpoints match" : "no endpoints match"),
             querying? ? "esc clears the filter" : "/ to edit the filter"}
          elsif @untested
            # Ahead of the lenses below: with them on too, turning this off still shows the most.
            {"no untested endpoints", Hotkeys.expand_menu_paths(@registry, "{space:sitemap.toggle-untested} shows the tested ones too")}
          elsif @hide_static && @scope.try(&.active?) != true
            {"only static assets so far — they are hidden", "#{static_chip} shows static assets"}
          elsif filtering? # in-scope subset is empty (Scope lens, no QL query)
            # Name the hide-static lens too when it is also on: turning `s` off is not the only
            # way back, and may not be the one that explains the empty tree.
            {"no endpoints in scope", @hide_static ? "static assets are hidden too — #{static_chip} shows them" : nil}
          else
            TrafficEmptyState.render(screen, tree, variant: :sitemap, listen: listen, capturing: capturing)
            return
          end
        screen.text(tree.x + 1, tree.y, msg, Theme.muted)
        screen.text(tree.x + 1, tree.y + 2, hint, Theme.muted) if hint && tree.h > 2
        return
      end

      rect = tree
      rows = visible_rows
      # Reserve the bottom row for the tag prompt while editing (the tree scrolls above it).
      list_h = @tagging ? {rect.h - 1, 0}.max : rect.h
      @list_last_h = list_h
      ensure_visible(rows.size, list_h)
      (0...list_h).each do |i|
        ri = @scroll + i
        break if ri >= rows.size
        draw_row(screen, rect, rows[ri], rect.y + i, ri == @selected, focused)
      end
      # `list_h`, not `rect.h`: while the tag prompt is open it owns the bottom row, and a
      # gauge measured against the full height would report a viewport one row taller than
      # the tree actually gets.
      Frame.scroll_gauge(screen, Rect.new(rect.x, rect.y, rect.w, list_h),
        rows.size, @scroll, focused, native_click: true) do |pos|
        select_index(pos.row)
        @scroll = pos.top
      end
      render_tag_prompt(screen, rect) if @tagging
    end

    # The in-body "tag › …" prompt on the bottom row while the tag editor is open.
    private def render_tag_prompt(screen : Screen, rect : Rect) : Nil
      y = rect.bottom - 1
      screen.fill(Rect.new(rect.x, y, rect.w, 1), Theme.panel)
      prefix = "tag › "
      screen.text(rect.x + 1, y, prefix, Theme.accent, Theme.panel)
      base = rect.x + 1 + prefix.size
      screen.input_line(base, y, @tag_buffer, @tag_cx, @tag_preedit, Theme.text_bright,
        bg: Theme.panel, width: {rect.w - prefix.size - 2, 0}.max)
    end

    # Draw one tree row: selection band + tree guides + marker + label + a right-aligned
    # cluster (path count on host rows, colored method chips on endpoint rows).
    private def draw_row(screen : Screen, rect : Rect, row : VisibleRow, y : Int32, selected : Bool, focused : Bool) : Nil
      node = row.node
      host = row.depth == 0
      # A marked row reads as a dim band with a FULLER gutter bar, so it stays
      # distinguishable from the cursor row (accent band) and from a cursor row that is ALSO
      # marked (accent band + full bar). Both glyphs are single-width, so no column moves.
      marked = mark_key(row).try { |k| @marks.marked?(k) } || false
      bg = if selected
             focused ? Theme.accent_bg : Theme.selection_dim
           elsif marked
             Theme.selection_dim
           else
             Theme.bg
           end
      if selected || marked
        screen.fill(Rect.new(rect.x, y, rect.w, 1), bg)
        screen.cell(rect.x, y, marked ? '▌' : '▎', Theme.accent, bg)
      end
      draw_guides(screen, rect, row, y, bg)

      mx = rect.x + 1 + row.depth * 2
      # A path deeper than the pane is wide (a crawler trap — MAX_DEPTH is 128) has no room for
      # its marker and label: draw only the guides that fit, never over the right border.
      return if mx + 2 >= rect.right - 1
      marker, mcolor = node_marker(node, host && node.in_scope)
      screen.cell(mx, y, marker, mcolor, bg)
      lx0 = mx + 2
      # Bound the label to the pane. Unbounded, a deeply-nested long leaf name overran
      # the pane's right BORDER and pushed label_end off-screen, so draw_cluster's
      # collision checks dropped this row's tag memo AND method chips. It's now clipped
      # (with an ellipsis) before whichever right column the row has.
      width = label_width(rect, node, host, lx0)
      lx = screen.text(lx0, y, row_label(row, width), label_color(host, node), bg, width: width)
      draw_cluster(screen, rect, node, host, y, bg, lx)
    end

    # The drawn label. A node that a target deeper than `Sitemap::MAX_DEPTH` was cut onto
    # gets a visible marker: its `path` is only a PREFIX of the captured target, so without
    # this the row reads as an ordinary leaf and the operator has no way to tell.
    # A compact row joins its chain with `/`, middle-truncated to `width` (`compact_label`).
    private def row_label(row : VisibleRow, width : Int32) : String
      node = row.node
      last = node.truncated ? "#{node.label} …+depth" : node.label
      return last unless segs = row.segments
      SitemapView.compact_label(segs[0...-1] + [last], width)
    end

    # `a/b/c/d` when it fits in `width` columns, else the first segment, `…`, and as many
    # trailing segments as fit — never fewer than the last (`a/…/c/d`, then `a/…/d`). What
    # still overflows is left to the caller's clip.
    def self.compact_label(segs : Array(String), width : Int32) : String
      full = segs.join('/')
      return full if segs.size < 3 || Screen.draw_width(full) <= width
      tail = segs.last
      i = segs.size - 2
      while i > 0 && Screen.draw_width("#{segs.first}/…/#{segs[i]}/#{tail}") <= width
        tail = "#{segs[i]}/#{tail}"
        i -= 1
      end
      "#{segs.first}/…/#{tail}"
    end

    # The label's max width: it stops before the tag column (when the node carries a
    # memo), else before the right cluster (methods/aside), else the pane's right edge,
    # always leaving COL_GAP and the border column clear.
    private def label_width(rect : Rect, node : Node, host : Bool, lx0 : Int32) : Int32
      cx = cluster_start(rect, node, host)
      limit =
        if node.tag && !node.grouped
          tag_right = tag_col_right(rect)
          tag_right = {tag_right, cx - COL_GAP - 1}.min if cx
          {tag_right - TAG_COL_W + 1, rect.x + 1}.max
        elsif cx
          cx
        else
          rect.right
        end
      {limit - lx0 - COL_GAP, 1}.max
    end

    # Right edge of the tag column (COL_GAP clear of the METHODS column).
    private def tag_col_right(rect : Rect) : Int32
      methods_col_x(rect) - COL_GAP - 1
    end

    # Left edge of the tag column.
    private def tag_col_left(rect : Rect) : Int32
      {tag_col_right(rect) - TAG_COL_W + 1, rect.x + 1}.max
    end

    # Left edge of the methods/aside column.
    private def methods_col_x(rect : Rect) : Int32
      {rect.right - METHODS_COL_W, rect.x + 1 + 12}.max
    end

    # Path memo in the tag column (" # note"), right-aligned and truncated to fit.
    # `tag_right` may be pulled left when methods/aside share the row.
    private def draw_tag_column(screen : Screen, rect : Rect, tag : String, y : Int32, bg : Color, label_end : Int32, tag_right : Int32) : Nil
      avail = tag_right - tag_col_left(rect) + 1
      return if avail < 5 # not worth a stub
      text = " # #{tag}"
      # Budget, right-alignment origin AND clip all in display COLUMNS. A memo of Hangul
      # syllables is one char but TWO columns each, so `text.size > avail` read false at
      # twice the budget (nothing truncated) and `tag_right - text.size + 1` started the run
      # columns too far right — through the mandated gap, over the METHODS chips and the
      # card's right border. `column_for` is the exact inverse of `draw_width` at cluster
      # boundaries, so the cut can never split a wide glyph. `comparer_view.cr#slot_short`
      # solves the same problem the same way.
      w = Screen.draw_width(text)
      if w > avail
        text = "#{text[0, Screen.column_for(text, avail - 1)]}…"
        w = Screen.draw_width(text)
      end
      x = tag_right - w + 1
      # `width:` as well as a column-derived origin: a hard ceiling at `tag_right`, so any
      # future drift between the measure and the draw clips instead of overwriting the
      # column to its right.
      screen.text(x, y, text, Theme.accent, bg, width: {tag_right - x + 1, 0}.max) if x >= label_end + 1
    end

    # Screen-x where the right cluster (methods/aside) begins; nil when the row has none.
    private def cluster_start(rect : Rect, node : Node, host : Bool) : Int32?
      if node.grouped
        w = fold_aside(node).size
        w += methods_width(node.fold_methods) + COL_GAP unless node.fold_methods.empty?
        return rect.right - w - 1
      elsif !host && !node.methods.empty?
        return rect.right - methods_width(node.methods) - 1
      else
        txt = text_aside(rect, node, host) || return nil
      end
      rect.right - txt.size - 1
    end

    # The aside of a host, or of a row no captured request put in the tree: a page a client was on,
    # else a path only JavaScript names. A host counts its paths, and says `0 paths` when a query
    # matched only pages there; one nothing was captured from is JavaScript's too. `cluster_start`
    # and `draw_cluster` both ask, so the label is clipped for exactly the aside that is drawn.
    private def text_aside(rect : Rect, node : Node, host : Bool) : String?
      return node.unrequested? ? JS_ASIDE : host_aside(rect, node) if host
      return ROUTE_ASIDE if node.route
      node.js_only? ? JS_ASIDE : nil
    end

    # The count, behind `UNSEEN_ASIDE` where the host's name leaves room for it. The tag of a host has
    # its own column, and the aside would be on top of it.
    private def host_aside(rect : Rect, node : Node) : String
      count = Gori.plural(node.endpoints, "path")
      return count if node.tag || !(origin = node.origin) || !@unseen.try(&.includes?(origin.key))
      return count if @hooked.try(&.call(origin.host))
      full = "#{UNSEEN_ASIDE} · #{count}"
      name = 3 + Screen.draw_width(node.label) # behind the cursor bar, the marker and its gap
      name + UNSEEN_GAP + full.size < rect.w ? full : count
    end

    # A fold row's right-hand count. A QUERY fold counts the query strings it stands for
    # (its absorbed query-less sibling is the path itself, not a variant), an id fold its
    # collapsed values, or routes when each is one. ONE home: `cluster_start` measures this
    # string and `draw_cluster` draws it, and a disagreement between the two silently shifts the
    # method chips.
    private def fold_aside(node : Node) : String
      return "#{node.children.size} #{route_fold?(node) ? "routes" : "values"}" unless node.query_fold
      n = Sitemap.query_variants(node)
      n == 1 ? "1 query" : "#{n} queries"
    end

    # Rendered width of a method-chip run (chips plus their 1-col gaps).
    private def methods_width(methods : Array(String)) : Int32
      methods.sum(&.size) + (methods.size - 1)
    end

    # Faint vertical guides at each ancestor level whose branch continues below this row.
    private def draw_guides(screen : Screen, rect : Rect, row : VisibleRow, y : Int32, bg : Color) : Nil
      (0...row.depth).each do |l|
        gx = rect.x + 1 + l * 2
        break if gx >= rect.right - 1
        screen.cell(gx, y, '│', Theme.border, bg) unless (row.guides & (1_u64 << l)) == 0
      end
    end

    # Label colour: in-scope hosts pop (bright); out-of-scope hosts recede (muted);
    # otherwise the depth tone (host bright, deeper nodes normal). `in_scope` is only ever
    # set on host nodes, so depth-0 alone decides the scope branch.
    private def label_color(host : Bool, node : Node) : Color
      return Theme.accent if node.grouped # the synthetic [1, 2, 3 …] fold pops as accent
      # Only JavaScript names it: recede behind traffic. A page a client was on does not.
      return Theme.muted if node.unrequested? && !node.on_route?
      if host && @scope_configured
        node.in_scope ? Theme.text_bright : Theme.muted
      else
        host ? Theme.text_bright : Theme.text
      end
    end

    # The right-aligned cluster: path memo in the tag column, then a folded-value count
    # (plus the fold's stand-in method chips) on group rows, an endpoint count on host
    # rows, or method chips on endpoint rows — one of the three per row.
    private def draw_cluster(screen : Screen, rect : Rect, node : Node, host : Bool, y : Int32, bg : Color, label_end : Int32) : Nil
      cluster_x = cluster_start(rect, node, host)
      tag_right = tag_col_right(rect)
      if cx = cluster_x
        tag_right = {tag_right, cx - COL_GAP - 1}.min
      end
      if t = node.tag
        draw_tag_column(screen, rect, t, y, bg, label_end, tag_right) unless node.grouped
      end
      if node.grouped
        # Chips at the right edge, folded-value count to their left: a collapsed fold has
        # to answer "which verbs" without being expanded, or the row hides what it stands for.
        shift =
          if node.fold_methods.empty?
            0
          else
            draw_methods(screen, rect, y, bg, node.fold_methods, label_end)
            methods_width(node.fold_methods) + COL_GAP
          end
        draw_aside(screen, rect, y, bg, fold_aside(node), label_end, shift)
      elsif !host && !node.methods.empty?
        draw_methods(screen, rect, y, bg, node.methods, label_end)
      elsif aside = text_aside(rect, node, host)
        draw_aside(screen, rect, y, bg, aside, label_end)
      end
    end

    # The marker glyph + colour for a node. In-scope hosts use a filled/hollow diamond
    # (fill encodes expand state); everything else keeps the chevron (folders) / bullet
    # (leaves) so the expand affordance is never lost.
    private def node_marker(node : Node, in_scope : Bool) : {Char, Color}
      if in_scope
        {node.expanded ? '◆' : '◇', Theme.accent}
      elsif node.leaf?
        {'▪', Theme.muted}
      else
        {node.expanded ? '▾' : '▸', Theme.muted}
      end
    end

    # Right-aligned muted aside ("3 paths" / "50 values"). Omitted when it would collide
    # with the label/tag to its left.
    # `right_shift` reserves columns already taken on the right (a fold's method chips).
    private def draw_aside(screen : Screen, rect : Rect, y : Int32, bg : Color, txt : String,
                           label_end : Int32, right_shift : Int32 = 0) : Nil
      start = rect.right - right_shift - txt.size - 1
      screen.text(start, y, txt, Theme.muted, bg) if start >= label_end + 1
    end

    # Right-aligned, per-verb-coloured method chips (GET green, POST/… yellow), mirroring
    # the History list. Dropped whole when it can't sit clear of the label.
    private def draw_methods(screen : Screen, rect : Rect, y : Int32, bg : Color, methods : Array(String), label_end : Int32) : Nil
      total = methods.sum(&.size) + (methods.size - 1) # +1-col gap between chips
      x = rect.right - total - 1
      return if x < label_end + 1
      methods.each_with_index do |m, i|
        x = screen.text(x, y, m, Theme.method_color(m), bg)
        x = screen.text(x, y, " ", Theme.muted, bg) if i < methods.size - 1
      end
    end

    # The first tree-row screen-y — mirrors render: filter bar, optional suggestion
    # row while querying, column header, then divider.
    private def list_top(rect : Rect) : Int32
      hdr_y = rect.y + 1
      hdr_y += 1 if @querying
      hdr_y + 2
    end

    private def render_ql_bar(screen : Screen, rect : Rect) : Nil
      if @querying
        screen.text(rect.x + 1, rect.y, QUERY_PREFIX, Theme.accent)
        base = rect.x + 1 + QUERY_PREFIX.size
        screen.input_line(base, rect.y, @query, @qcx, @preedit, Theme.text_bright,
          width: rect.w - QUERY_PREFIX.size - 2,
          colors: Highlight.filter_query(@query, Theme.text_bright, known: QL_KNOWN, shaped: QL_SHAPED))
        return
      end

      lx = Frame.right_text_chain(screen, rect.right - 1, rect.y, rect.x + 2,
        ql_bar_chips.map { |(_, text, color)| {text, color} })

      left_w = {lx - (rect.x + 1) - 1, 0}.max
      if !@query.blank?
        # The committed query stays highlighted — this readout is what you scan to
        # check how the active filter is actually being read.
        qx = screen.text(rect.x + 1, rect.y, ": ", Theme.muted, width: left_w)
        screen.styled_text(qx, rect.y, @query, Highlight.filter_query(@query, Theme.text, known: QL_KNOWN, shaped: QL_SHAPED),
          Theme.text, width: {rect.x + 1 + left_w - qx, 0}.max)
      else
        # No QL query typed — whether or not a Scope lens is active. The key, not the grammar
        # (that is named once `/` opens), and not "(in-scope only)": the Scope lens is already
        # signalled by the `s` chip on the right, and the next move here is to ADD a query.
        screen.text(rect.x + 1, rect.y, Shortcut.filter_prompt(@registry, "sitemap.query", left_w), Theme.muted, width: left_w)
      end
    end

    # The filter bar's right cluster as `{tag, text, colour}`, RIGHT-TO-LEFT — the order
    # `Frame.right_text_chain` draws in.
    #
    # Right cluster: the scope-lens chip (always shown so the `s` toggle is discoverable — the
    # Scope lens filters the tree too) and, when filtering, the matching host count. The
    # `g:fold` toggle keeps the scope chip's accent/muted dress so the two lenses read as one
    # cluster, and its `g` chord stays in view (folding on vs off renders identically when a
    # tree has no ids to fold).
    #
    # ONE tagged list, mapped for the paint and again for `ql_chip_at` — see
    # HistoryView#ql_bar_chips, which this mirrors, for why the hit-test may not rebuild it.
    private def ql_bar_chips : Array({Symbol, String, Color})
      chips = [] of {Symbol, String, Color}
      chips << {:count, "#{@hosts.size}h", Theme.muted} if filtering?
      scope_on = @scope.try(&.active?) == true
      scope_key = key_label("scope.toggle-lens", "s")
      chips << (scope_on ? {:scope, "#{scope_key} scope:on(#{@scope.try(&.size) || 0})", Theme.accent} : {:scope, "#{scope_key} scope:off", Theme.muted})
      chips << {:fold, "#{key_label("sitemap.toggle-grouping", "g")}:fold", @grouping ? Theme.accent : Theme.muted}
      chips << {:untested, "untested", Theme.accent} if @untested
      chips << {:static, "static:hidden", Theme.accent} if @hide_static # see HistoryView's
      chips << {:mark, mark_chip_text.not_nil!, Theme.accent} if mark_chip_text
      chips
    end

    private def key_label(id : String, fallback : String) : String
      Shortcut.badge(@registry, id, fallback)
    end

    # Which filter-bar chip is under (mx, my) — :count | :scope | :fold | :untested | :static |
    # :mark, or nil for a miss. Same geometry as the paint, off the same tagged list; nil while the bar is being
    # EDITED, where those cells hold the query text instead (see HistoryView#ql_chip_at).
    def ql_chip_at(rect : Rect, mx : Int32, my : Int32) : Symbol?
      return nil if @querying
      return nil if rect.empty?
      Frame.right_text_chain_hit(mx, my, rect.y, rect.right - 1, rect.x + 2,
        ql_bar_chips.map { |(tag, text, _)| {tag, text} })
    end

    # True when (mx, my) is on the filter bar row — the query readout / `/ filter` hint left of
    # the chips, which a click opens for editing the way `/` does. `ql_chip_at` is asked FIRST
    # (see SitemapController#click_filter_bar); what is left of it is the field.
    def ql_bar_at?(rect : Rect, mx : Int32, my : Int32) : Bool
      return false if rect.empty?
      my == rect.y && mx >= rect.x && mx < rect.right
    end

    # Mark count, drawn right-to-left ending just left of `right_x`; returns the new left edge
    # of the chip cluster. Always shown while any mark is set — marks deliberately survive a
    # sub-tab switch and a reload, so this chip is what keeps the set from being invisible when
    # you come back. The hidden split covers marks the current filter/expand state doesn't
    # show, so the count never silently exceeds what's on screen.
    # The mark chip's TEXT, or nil when nothing is marked — see HistoryView#mark_chip_text.
    private def mark_chip_text : String?
      return nil if @marks.empty?
      hidden = marked_hidden_count
      hidden > 0 ? "#{@marks.size} marked ·#{hidden} hidden" : "#{@marks.size} marked"
    end

    private def render_column_headers(screen : Screen, rect : Rect, hdr_y : Int32) : Nil
      label_x = rect.x + 1
      methods_x = methods_col_x(rect)
      tag_right = tag_col_right(rect)
      label_w = {tag_col_left(rect) - label_x - 1, 6}.max
      screen.text(label_x, hdr_y, "HOST / PATH", Theme.muted, width: label_w) if label_w > 0
      tag_hdr = "TAG"
      screen.text(tag_right - tag_hdr.size + 1, hdr_y, tag_hdr, Theme.muted) if tag_right - tag_hdr.size + 1 > label_x
      screen.text(methods_x, hdr_y, "METHODS", Theme.muted, width: METHODS_COL_W)
    end

    private def render_suggestions(screen : Screen, rect : Rect, y : Int32) : Nil
      sugg = query_suggestions
      unless sugg.empty?
        QuerySuggest.render(screen, rect.x + 1, y, rect.w - 2, sugg)
        return
      end
      # No live completions to Tab through. At a cold start (nothing typed yet, or the
      # cursor sits just after a space) show a standing hint so the query language is
      # discoverable from the moment `/` opens; on a non-empty token with no match stay
      # quiet — the user is deliberately free-texting a word.
      return unless QuerySuggest.hint_slot?(current_token)
      screen.text(rect.x + 1, y, QUERY_HINT, Theme.muted, width: rect.w - 2)
    end

    # Inverts render's tree placement (offset below the chrome band) to find which
    # visible_rows index a click lands on; nil past the last populated row.
    def row_at(rect : Rect, mx : Int32, my : Int32) : Int32?
      return nil if mx < rect.x || mx >= rect.right # reject the frame border columns (mirror the other list helpers)
      top = list_top(rect)
      i = my - top
      # `@tagging` takes the bottom row for the prompt, exactly as render and the gauge on
      # the same pass already account for. Without it a click on the `tag › …` prompt row
      # selected the tree row one past the last VISIBLE one — and on the marker column it
      # folded a node the operator could not see. Same shape as the Colormarker note row.
      bottom = @tagging ? rect.bottom - 1 : rect.bottom
      return nil if i < 0 || i >= {bottom - top, 0}.max
      idx = @scroll + i
      idx < visible_rows.size ? idx : nil
    end

    # The row a click on the scroll gauge asks for. The gauge rides the frame's right hairline
    # — one column outside the list rect, which is why `row_at` cannot answer it — and `@scroll`
    # here is DERIVED from the selection by `ensure_visible`, so the answer is a selection, not
    # an offset. See `Frame.scroll_gauge_row`.
    def gauge_row_at(rect : Rect, mx : Int32, my : Int32) : Int32?
      rows = visible_rows
      # The rect render draws the gauge over: the tree below the chrome band (`list_top`), and
      # `list_h` — while the tag prompt is open the tree gets one row less.
      top = list_top(rect)
      tree_h = {rect.bottom - top, 0}.max
      list_h = @tagging ? {tree_h - 1, 0}.max : tree_h
      Frame.scroll_gauge_row(Rect.new(rect.x, top, rect.w, list_h), rows.size, mx, my)
    end

    # Inverts render's marker column `rect.x + 1 + depth*2` for visible_rows[ri].
    # Whether row `idx` is an endpoint (nothing to expand) rather than a folder. A grouped
    # fold reads as a folder: it has children to show, even when its own path is synthetic.
    def leaf_at?(idx : Int32) : Bool
      row = visible_rows[idx]?
      return false unless row
      row.node.leaf?
    end

    def selected_leaf? : Bool
      leaf_at?(@selected)
    end

    def marker_hit?(rect : Rect, mx : Int32, ri : Int32) : Bool
      row = visible_rows[ri]?
      return false unless row
      mx == rect.x + 1 + row.depth * 2
    end

    # The cursor row index — what lets the controller tell a click that MOVES the selection
    # from one that lands on the row already under it (only the former is a cursor gesture).
    def selected_index : Int32
      @selected
    end

    # Rows the tree currently SHOWS — folds and the `/` filter already applied. O(1) after
    # the first call per reload (`visible_rows` memoises into @visible_cache), which is what
    # makes it safe for the 50 ms ui-state identity (#1091).
    def row_count : Int32
      visible_rows.size
    end

    # The cursor row's mark key, or nil on a fold / empty tree — the public form of the
    # `mark_key(visible_rows[@selected])` the mark gestures already take.
    def selected_mark_key : {String, String}?
      visible_rows[@selected]?.try { |r| mark_key(r) }
    end

    # Mirrors `move`: set @selected clamped to the populated rows.
    def select_index(idx : Int32) : Nil
      rows = visible_rows
      return if rows.empty?
      @selected = idx.clamp(0, rows.size - 1)
    end

    # Single-click design: select the row, then expand/collapse it via `toggle`.
    def toggle_at(idx : Int32) : Nil
      select_index(idx)
      toggle
    end

    private def selected_node : Node?
      rows = visible_rows
      rows[@selected]?.try(&.node)
    end

    private def visible_rows : Array(VisibleRow)
      @visible_cache ||= begin
        rows = [] of VisibleRow
        @hosts.each_with_index { |host, i| collect(host, 0, 0_u64, i < @hosts.size - 1, rows, host) }
        rows
      end
    end

    # Flatten the expanded tree, threading the tree-guide bitmask down. `has_next` is
    # whether `node` has a following sibling: when it does, descendants draw a `│` at
    # `node`'s level (bit `depth`) so the branch reads as continuing. `root` is the depth-0
    # ancestor, carried down so every row knows its origin without a back-walk.
    # Explicit stack rather than native recursion (see `Sitemap.post_order`): this walk is
    # PRE-order and threads depth + the guide bitmask DOWN, so children are pushed in
    # REVERSE and popped left-to-right, which reproduces the recursion's row order exactly.
    # It only descends into EXPANDED nodes — but the factory-default expand depth is "fully
    # expanded" (`Sitemap.apply_expand_depth!`, depth < 0), so on a default install this
    # walks the whole tree and was a live stack-overflow path like the other seven.
    private def collect(node : Node, depth : Int32, guides : UInt64, has_next : Bool,
                        rows : Array(VisibleRow), root : Node) : Nil
      stack = [{node, depth, guides, has_next}]
      while entry = stack.pop?
        n, d, g, hn = entry
        segs = nil
        # Host rows never compact; below them, walk the chain down to its deepest node.
        while d > 0 && compact?(n)
          # A folded-through node is open by construction: mark it so, or a later sibling that
          # breaks the chain would bring it back collapsed (the expand-depth default) and hide
          # the subtree the operator had opened from the merged row.
          n.expanded = true
          (segs ||= [n.label]) << (n = n.children.first).label
        end
        rows << VisibleRow.new(n, d, g, root, segs)
        next unless n.expanded
        child_guides = hn ? (g | (1_u64 << d)) : g
        last = n.children.size - 1
        i = last
        while i >= 0
          stack << {n.children[i], d + 1, child_guides, i < last}
          i -= 1
        end
      end
    end

    # The folders a compact row hides, deepest first (`api/v1/users` → `/api/v1`, `/api`); empty
    # on a plain row. Discover offers them as start targets, so a folder that draws no row of its
    # own can still be crawled under.
    def selected_chain_paths : Array(String)
      paths = [] of String
      return paths unless (row = visible_rows[@selected]?) && (segs = row.segments)
      path = row.node.path
      (segs.size - 1).times do
        break unless (i = path.rindex('/')) && i > 0
        paths << (path = path[0, i])
      end
      paths
    end

    # Whether `node` folds into its only child on one compact row: a plain folder — no method,
    # tag, fold, or `js`/`route` aside of its own that the merged row would hide — whose child is a
    # plain folder too. An endpoint leaf keeps its own row (as a file does in VS Code), and so
    # does an id/query fold: a fold row cannot be marked or tagged, so swallowing its parent
    # would take those away from the parent's path. The intermediate nodes' own expand state
    # is moot: they draw no row. The `#` above a hash route is no folder of its own, so it joins a
    # leaf too: `#/orders`.
    private def compact?(node : Node) : Bool
      return false unless node.children.size == 1 && node.methods.empty? && node.tag.nil?
      return false if node.grouped || node.truncated || node.js_only? || node.route
      child = node.children.first
      (!child.leaf? || HASH_ROOTS.includes?(node.label)) && !child.grouped
    end

    # `total` is `visible_rows.size` — the FLATTENED tree the caller already has in hand and
    # the draw loop walks, not the node count. reload's `prev_scroll.clamp(0, rows.size-1)`
    # can leave @scroll above (total - h) after the tree shrinks; see `Viewport.clamp_scroll`.
    private def ensure_visible(total : Int32, h : Int32) : Nil
      @scroll = Viewport.scroll_to_show(@selected, @scroll, h, total)
    end
  end
end
