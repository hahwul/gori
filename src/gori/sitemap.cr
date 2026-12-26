require "uri"
require "./url"
require "./discover/url"
require "./page_routes/route"

module Gori
  # The host → path-segment endpoint tree built from distinct (host, method,
  # target) rows — the data model + pure algorithms shared by the Sitemap TUI tab
  # (Tui::SitemapView, which layers scope markers / path tags / rendering on top)
  # and the headless `gori run sitemap`. Keeping the tree-building in ONE place
  # means the CLI report has the same shape (path normalisation, id folding,
  # path tags, endpoint counts) as the interactive tab. No terminal/Screen deps
  # here — pure values over the Store read-model. Every distinct segment keeps its
  # own node; folding is an explicit, reversible view choice (P3), never a
  # parse-time assumption.
  module Sitemap
    # Where a host row's endpoints were sent: scheme + host + port, the one identity a host row
    # has in a tree built from `Store#sitemap_origin_entries` (#1371). Keyed on the host alone,
    # `http://h:19021`, `http://h:19022` and `https://h:8443` collapsed into one `h` row whose
    # paths no longer said which service answered them — and `gori run sitemap --format paths`
    # printed `h/only-tls`, which cannot be turned back into a URL.
    #
    # `host` is as captured (flows keep it that way), so `Example.test` and `example.test` stay
    # two origins exactly as they were two hosts.
    record Origin, scheme : String, host : String, port : Int32 do
      # `scheme://authority` — an IPv6 literal bracketed and the scheme's default port elided,
      # by `Url.authority`, so an ordinary `https` host reads `https://acme.test` and only a
      # non-default port is spelled out. What a host row draws and what `paths` prefixes.
      def label : String
        "#{scheme}://#{Url.authority(scheme, host, port)}"
      end

      # What tells it from another whatever case the client wrote the host in.
      def key : {String, String, Int32}
        {scheme, host.downcase, port}
      end
    end

    # Pure-numeric siblings beyond this count under one parent fold into a single
    # `[1, 2, 3 … +N]` group node (path-param explosion like /users/1,2,3…).
    SEQUENCE_GROUP_THRESHOLD = 10

    # Opaque-id siblings ({uuid}/{hex}) fold as soon as there are this many. A UUID is
    # self-evidently an id at ANY count, unlike a number where /v1 and /v2 are real
    # distinct routes — hence the 5× lower bar than SEQUENCE_GROUP_THRESHOLD.
    TEMPLATE_GROUP_THRESHOLD = 2

    # Segment lengths that gate the classifier's regexes (see `template_class`).
    DATE_LEN = 10 # 2026-07-19
    UUID_LEN = 36 # 8-4-4-4-12 with dashes
    HEX_MIN  = 12 # Url::HEX's floor

    # Joins a fold's parent path to its label to form `Node#fold_key`. NUL can't appear
    # in a request target, so a fold key can never collide with a real `path` — including
    # a literal `/users/{uuid}` segment, which captured traffic really does contain when
    # a client ships an un-interpolated template.
    FOLD_SEP = '\0'

    # The labels `fold_templates!` gives its synthetic nodes. A fold carrying one of these
    # is an ID fold, as opposed to a numeric-run fold from `group_sequences!` — the CLI
    # text renderer and the JSON discriminator both have to tell the two apart.
    TEMPLATE_LABELS = {"{uuid}", "{hex}", "{date}"}

    # Most path segments a single target contributes to the tree. Beyond this the target is
    # cut and the node it lands on is flagged `truncated` (see `add`, which carries the
    # measured memory curve that makes this necessary).
    #
    # The bound is on the DERIVED tree, never on the capture: the flow keeps its target
    # byte-exact and History renders it in full (P7). What a deeper target loses is only its
    # tail's separate nodes in this projection — the endpoint still appears, at the cut path.
    #
    # 128 is far past anything real (public APIs sit under ~30 segments) and still keeps the
    # adversarial case bounded: `Store::SITEMAP_MAX` caps the query at 10k endpoints, so even
    # 10k targets sharing no prefix at all cost megabytes here rather than gigabytes.
    MAX_DEPTH = 128

    # One tree node: a host (depth 0) or a path segment. Besides the structural
    # fields the builder always sets (label/children/methods/path), it carries
    # presentation state that consumers populate: `expanded`/`in_scope` (TUI render
    # only), `endpoints` (stamped by `endpoint_count`), `tag` (stamped by
    # `stamp_tags!`), `grouped` (set by `group_sequences!` on synthetic fold nodes).
    class Node
      getter label : String
      getter children : Array(Node)
      property methods : Array(String)
      property expanded : Bool
      # Scope state, meaningful only on host (depth-0) nodes (TUI marker/dimming).
      property in_scope : Bool
      property endpoints : Int32 # # of captured endpoints (nodes with methods) under it
      # Full URL path from the host root ("" on the host node, "/" for the bare root),
      # stamped during `add`. Stable regardless of how grouping later reshapes the tree,
      # so it's the durable key for a path tag.
      property path : String
      # Optional free-text memo pinned to this (host, path) (V17). nil = untagged.
      property tag : String?
      # A synthetic fold node: its children are the real siblings it collapsed — a
      # numeric run `[1, 2, 3 … +N]` from `group_sequences!`, or an opaque-id class
      # `{uuid}`/`{hex}`/`{date}` from `fold_templates!`. Not a real path — never tagged.
      property grouped : Bool
      # On a fold node, the `path` of the parent it was inserted under. `path` itself
      # stays "" (a fold is not a real endpoint), so this plus `label` is the fold's
      # only durable identity — what keeps a user-expanded fold open across a reload,
      # and what Discover uses as the container to scan ("/users", not one uuid child).
      property fold_parent : String?
      # On a fold node, the union of its folded children's OWN methods — what lets a
      # COLLAPSED row still answer "which verbs does /users/{uuid} take". Deliberately
      # kept out of `methods`: `endpoint_count` treats any node carrying a method as an
      # endpoint, so putting them there would inflate every host's path count, and the
      # flat `paths` output would start emitting synthetic rows.
      property fold_methods : Array(String)
      # On a fold node, whether it is a QUERY fold from `fold_queries!` — the variants of one
      # path that differ only by their query string. It is the one fold whose label is a real
      # path segment rather than a placeholder, so unlike `{uuid}`/`[1, 2, 3 …]` it also
      # carries a real `path` (see `fold_queries_node!`). Still `grouped`, hence still not
      # taggable/markable: the tag key is the node path INCLUDING the query, and this row
      # stands for several of those at once.
      property query_fold : Bool
      # This node is where a target deeper than `Sitemap::MAX_DEPTH` segments was cut, so
      # its `path` is a PREFIX of the captured target rather than the whole of it, and its
      # methods are those of one or more deeper endpoints folded onto it. Display-only — the
      # captured request is untouched and History still shows the target verbatim (P7).
      property truncated : Bool
      # How many captured flows' JavaScript REFERENCES this node's path (#1243), stamped by
      # `attach_js_refs!`. On a node carrying methods it is a count beside the traffic; on a
      # method-less one it is the only reason the path is known to have been named at all.
      property js_refs : Int32
      # This node exists ONLY because JavaScript referenced it (or a path under it), or a client
      # was on that page (`route`) — no captured request reaches it or anything below it.
      # Never carries a method, so `endpoint_count` and every "N endpoints" figure stay
      # traffic-only (P3).
      property? unrequested : Bool
      # This path as a page a client was on, when no captured request fetched it (`PageRoutes`),
      # stamped by `attach_page_routes!`. nil on any other node, one with methods included.
      property route : PageRoutes::Route?
      # An `unrequested` node on the way to such a page: a client was here, so it is not drawn
      # receding as a path only JavaScript names is.
      property? on_route : Bool
      # On a host (depth-0) node built from origin entries, the origin its endpoints were sent
      # to; the `label` is then `Origin#label`. nil on a path node, and on a host node of a
      # HOST-level tree (`build` over bare (host, method, target) triples — the retest diff's
      # keys), where the label is the bare host.
      property origin : Origin?
      # Active tool token → recorded flows or saved fuzz results (`Coverage#stamp!`); nil when none touched this node.
      property touched_by : Hash(String, Int64)?

      # Build-time label→child index so `child` is O(1) instead of a linear sibling scan —
      # a path-param explosion (thousands of `/users/<id>` siblings under one parent) made
      # the old `@children.find` O(n²) over a whole build. `@children` stays an ordered Array
      # (insertion order = render order, unchanged), so the index only accelerates lookup and
      # is never read after `build` (group_sequences! reshapes @children directly).
      def initialize(@label : String)
        @children = [] of Node
        @child_index = {} of String => Node
        @methods = [] of String
        @expanded = true
        @in_scope = false
        @endpoints = 0
        @path = ""
        @tag = nil
        @grouped = false
        @fold_parent = nil
        @fold_methods = [] of String
        @query_fold = false
        @truncated = false
        @js_refs = 0
        @unrequested = false
        @on_route = false
        @origin = nil
        @touched_by = nil
      end

      # The bare host a host (depth-0) node stands for: its origin's host, or the label of a
      # host-level node. What every host-keyed question asks with — a path tag
      # (`sitemap_tags` is keyed on (host, path)), a `host` scope rule, a flow lookup — none
      # of which may be handed the `scheme://host:port` label. Meaningless below depth 0.
      def host : String
        @origin.try(&.host) || @label
      end

      # The durable key for a fold node (nil on a real node). FOLD_SEP can't occur in a
      # request target, so this never collides with a real `path`.
      def fold_key : String?
        (fp = @fold_parent) ? "#{fp}#{FOLD_SEP}#{@label}" : nil
      end

      def child(label : String) : Node
        @child_index[label] ||= begin
          node = Node.new(label)
          @children << node
          node
        end
      end

      # The child labelled `label`, or nil — `child` without creating one. Build-time only, like
      # `child`: the index is not maintained once a fold reshapes `@children`.
      def child?(label : String) : Node?
        @child_index[label]?
      end

      def leaf? : Bool
        @children.empty?
      end

      # A path JavaScript names that no captured request reaches as such: an unrequested node,
      # or a traffic folder (`/api` above `/api/users`) that was never itself requested.
      def js_only? : Bool
        @js_refs > 0 && @methods.empty?
      end

      # An ID fold from `fold_templates!` (vs a numeric-run fold from `group_sequences!`).
      def template? : Bool
        @grouped && TEMPLATE_LABELS.includes?(@label)
      end
    end

    # Build the ORIGIN-rooted tree from distinct (scheme, host, port, method, target) endpoints
    # (`Store#sitemap_origin_entries`) — what the Sitemap tab and `gori run sitemap` draw. One
    # host node per `Origin`, labelled `Origin#label`, so two ports or two schemes of one host
    # are two roots (#1371). Every distinct path segment is its own node; the tree `build`
    # returns is always literal. Folding is separate and opt-in, in three passes run in this
    # order: `fold_templates!` (opaque ids), `group_sequences!` (numeric runs), then
    # `fold_queries!` (query-string variants). All three WRAP their children rather than
    # rewriting any node's `path`. The first two are ONE axis (`g` / `--no-group`); the query
    # fold is its own (`--no-fold-query`), so turning off id folding does not spill the query
    # variants back into the tree.
    #
    # The roots are sorted by (host, scheme, port). The read is ordered host-first, so hosts
    # already arrive in order, but the origins of one host would otherwise interleave by
    # whichever of them held the smaller target.
    def self.build(entries : Enumerable(Store::SitemapOriginEntry)) : Array(Node)
      hosts = [] of Node
      index = {} of Origin => Node # O(1) origin lookup (a scan can surface thousands of hosts)
      entries.each do |e|
        origin = Origin.new(e.scheme, e.host, e.port)
        host_node = index[origin] ||= begin
          node = Node.new(origin.label)
          node.origin = origin
          hosts << node
          node
        end
        insert(host_node, normalize_path(e.target), e.method)
      end
      sort_roots!(hosts)
    end

    # The HOST-level tree from distinct (host, method, target) triples: one root per bare host,
    # whatever scheme or port its flows used. What the retest diff keys its templates on
    # (`Diff::Templates`, which compares hosts across two engagements); every surface that
    # draws a tree for the operator builds from origins instead (see above).
    def self.build(entries : Enumerable({String, String, String})) : Array(Node)
      hosts = [] of Node
      host_index = {} of String => Node # O(1) host lookup (a scan can surface thousands of hosts)
      entries.each { |(host, method, target)| add(hosts, host, normalize_path(target), method, host_index) }
      hosts
    end

    # Insert one endpoint into a host-level `hosts`, creating host/segment nodes as needed.
    # `host_index` (optional) accelerates the host lookup to O(1); without it the host is
    # found by scan.
    def self.add(hosts : Array(Node), host : String, path : String, method : String,
                 host_index : Hash(String, Node)? = nil) : Nil
      host_node =
        if host_index
          host_index[host] ||= begin
            node = Node.new(host)
            hosts << node
            node
          end
        else
          hosts.find { |h| h.label == host } || begin
            node = Node.new(host)
            hosts << node
            node
          end
        end
      insert(host_node, path, method)
    end

    # Insert one endpoint under `host_node`, creating segment nodes as needed. The accumulated
    # absolute path is stamped on each node (the durable tag key).
    private def self.insert(host_node : Node, path : String, method : String) : Nil
      segments, truncated = segments_of(path)
      if segments.empty?
        leaf = root_leaf(path)
        node = host_node.child(leaf)
        node.path = root_path(path)
      else
        # MEASURED, and the reason MAX_DEPTH exists: every node stores its FULL path from
        # the root (`Node#path`, the durable tag key), so both this loop's `acc` and the
        # tree's memory are QUADRATIC in segment count. Sitemap.build alone, no walker:
        # 109 MB at 5k segments, 404 MB at 10k, 1.6 GB at 20k, 6.6 GB at 40k, 28 GB at 80k,
        # OOM-killed at 160k — reachable from ONE captured or imported request, and long
        # before any traversal runs out of stack.
        acc = ""
        node = host_node
        segments.each do |seg|
          node = node.child(seg)
          # A node already carrying a path was stamped by an earlier target that walked this
          # same prefix, and `path` IS `"#{acc}/#{seg}"` — the stamp above built it from the
          # identical parent chain — so reuse the string instead of rebuilding it. The stamp
          # was idempotent, but the concatenation feeding it was not free: every endpoint
          # re-minted the WHOLE prefix chain, which is the O(depth²) bytes the comment above
          # describes paid once per endpoint rather than once per node. A crawl's targets
          # share their prefixes almost entirely, so that was nearly all of it.
          acc = node.path.empty? ? "#{acc}/#{seg}" : node.path
          node.path = acc
        end
        # Sticky: another target may reach this same node without being truncated itself,
        # and the node's path is a prefix either way once one of them was cut.
        node.truncated = true if truncated
      end
      node.methods << method unless node.methods.includes?(method)
    end

    # Attach the endpoints captured JavaScript references (#1243, `Store#js_ref_nodes`) to a
    # freshly BUILT tree: a reference whose path already has a node adds its count there, and
    # one whose path does not grows `unrequested` nodes down to it. Runs right after `build` —
    # before tags, the tag filter and every fold, which then treat these nodes as ordinary
    # ones — at both call sites (`SitemapView#apply_reload`, the CLI's `collect_sitemap`), so
    # the two keep the same order.
    #
    # A reference lands on the host node of its own ORIGIN (a `JsRefNode` carries scheme and
    # port, #1371), hosts compared case-insensitively (a reference's host is `Url.parse`'s
    # lowercased one, a flow keeps its host as captured). On a host-level tree, whose roots have
    # no origin, it lands on its host. An origin the tree does not hold is grown as an
    # `unrequested` root:
    #
    #   · never for an origin that HAS captured traffic (`JsRefNode#origin_captured`): the tree
    #     lacking it means a lens hid it, and its references stay hidden with it.
    #   · when the tree already holds that HOST under another origin — the host is known, which
    #     is `JsRefs.visible_host?`'s rule, and a bundle on `http://h:8080` naming
    #     `http://h:9090/api` says a second service exists there that nobody requested. Placed
    #     after that host's last root, so a host's origins stay together.
    #   · otherwise only when `new_host` says so for that reference — `JsRefs.visible_host?` is
    #     the rule — so a bundle full of `www.w3.org` namespaces does not grow a host per
    #     namespace.
    #
    # Reuses `segments_of`, so a reference lands on exactly the node path a request for it
    # would, depth cut included. Nothing here adds a METHOD.
    def self.attach_js_refs!(hosts : Array(Node), refs : Enumerable(Store::JsRefNode),
                             & : Store::JsRefNode -> Bool) : Nil
      by_origin = {} of {String, String, Int32} => Node
      by_host = {} of String => Node # a host-level tree's roots, which carry no origin
      known = Set(String).new        # hosts the tree held BEFORE any growth here
      hosts.each do |h|
        known << h.host.downcase
        if o = h.origin
          by_origin[o.key] ||= h
        else
          by_host[h.label.downcase] ||= h
        end
      end
      variants = {} of UInt64 => Hash(String, Node) # per parent, built on first miss
      grown = Set({String, String, Int32}).new      # origins added here, not captured
      refs.each do |r|
        key = {r.scheme, r.host.downcase, r.port}
        host_node = by_origin[key]? || by_host[key[1]]?
        # Every reference under an origin the tree lacked is judged, not only the one that grew
        # it: the rule reads the reference's URL (a scope include can name `host/v1`), so which
        # of a host's references show must not depend on which sorted first. `JsRefs.list`
        # judges every endpoint the same way.
        if host_node.nil? || grown.includes?(key)
          # A captured origin missing from the tree was hidden by a lens (hide-static, the scope
          # lens), so its references stay hidden with it rather than bringing it back as a
          # "never requested" root — the rule `JsRefs.attach!` keeps for a whole host.
          next if r.origin_captured
          next unless known.includes?(key[1]) || yield r
        end
        unless host_node
          host_node = by_origin[key] = grow_origin(hosts, r)
          grown << key
        end
        attach_ref(host_node, r, variants)
      end
    end

    # A new `unrequested` root for the reference's origin, placed after the last root of the
    # same host when there is one (else at the end).
    private def self.grow_origin(hosts : Array(Node), r : Store::JsRefNode) : Node
      origin = Origin.new(r.scheme, r.host, r.port)
      node = Node.new(origin.label)
      node.origin = origin
      node.unrequested = true
      down = r.host.downcase
      if at = hosts.rindex { |h| h.host.downcase == down }
        hosts.insert(at + 1, node)
      else
        hosts << node
      end
      node
    end

    # Walk (and grow) one reference's path under its host node and count it there.
    private def self.attach_ref(host_node : Node, r : Store::JsRefNode,
                                variants : Hash(UInt64, Hash(String, Node))) : Nil
      segments, truncated = segments_of(r.path)
      return if segments.empty? # the bare root is never stored (`JsRefs.resolve`)
      if r.path.includes?(JsRefs::EXPR) && (hit = templated_hit(host_node, segments, 0, variants))
        hit.truncated = true if truncated
        hit.js_refs += r.flows
        return
      end
      node = grow_path(host_node, segments, variants) { }
      node.truncated = true if truncated
      node.js_refs += r.flows
    end

    # The node `segments` lead to under `host_node`, growing `unrequested` ones where the tree has
    # none. Yields every node on the way, the last included. `reached` answers whether a request
    # the tree was built without has this path.
    private def self.grow_path(host_node : Node, segments : Array(String),
                               variants : Hash(UInt64, Hash(String, Node)), reached : (String -> Bool)? = nil, & : Node ->) : Node
      node = host_node
      acc = ""
      last = segments.size - 1
      segments.each_with_index do |seg, i|
        # A reference is query-less and a capture rides its query on the last segment, so
        # `/api/search` must land on the captured `search?q=shoes` rather than grow a sibling
        # that claims the path was never requested (the list answers "requested" for it).
        if existing = node.child?(seg) || (i == last ? captured_variant(node, seg, variants) : nil)
          node = existing
        else
          # A document captured as `/app?v=1` is a leaf, so what lies below `/app` needs a folder
          # beside it. That one a request did reach.
          beside = i < last && captured_variant(node, seg, variants)
          node = node.child(seg)
          node.unrequested = !beside && !reached.try(&.call("#{acc}/#{seg}"))
        end
        acc = node.path.empty? ? "#{acc}/#{seg}" : node.path
        node.path = acc
        yield node
      end
      node
    end

    # Draw the pages a client was on that no captured request fetched (`PageRoutes`), each under
    # the root of its own origin. An origin the tree does not hold is hidden by a lens, so its
    # pages stay hidden with it. Runs where `attach_js_refs!` does, and before it, so what a
    # client did comes first among the grown siblings.
    #
    # `left_out` and `reached` are what a query left out of the tree (`PageRoutes::Picked`): origins
    # to add a root for, with no request below it, and paths that do have one.
    def self.attach_page_routes!(hosts : Array(Node), routes : Enumerable(PageRoutes::Route),
                                 left_out : Array(Origin) = [] of Origin, reached = Set(PageRoutes::Key).new) : Nil
      roots = {} of {String, String, Int32} => Node
      hosts.each { |h| h.origin.try { |o| roots[o.key] ||= h } }
      added = left_out.to_h { |o| {o.key, o} }
      drawn = hosts.size
      variants = {} of UInt64 => Hash(String, Node)
      routes.each do |r|
        segments, truncated = segments_of(r.path)
        next if segments.empty?
        origin = {r.scheme, r.host.downcase, r.port}
        next unless root = roots[origin]? || added[origin]?.try { |o| roots[origin] = empty_root(o).tap { |node| hosts << node } }
        node = grow_path(root, segments, variants, ->(path : String) { reached.includes?({*origin, path}) }) do |n|
          n.on_route = true if n.unrequested?
        end
        next unless node.methods.empty?
        node.truncated = true if truncated
        node.route = r
      end
      sort_roots!(hosts) if hosts.size > drawn
    end

    private def self.empty_root(origin : Origin) : Node
      node = Node.new(origin.label)
      node.origin = origin
      node
    end

    private def self.sort_roots!(hosts : Array(Node)) : Array(Node)
      hosts.sort_by! { |h| {h.host, h.origin.try(&.scheme) || "", h.origin.try(&.port) || 0} }
    end

    # The captured endpoint a templated reference names (`JsRefs.segment_matches?`), or nil — so
    # `/api/users/{expr}` lands on the captured `/api/users/5` that `JsRefs.list` calls
    # requested, rather than growing a never-requested `{expr}` node beside it.
    private def self.templated_hit(node : Node, segments : Array(String), i : Int32,
                                   variants : Hash(UInt64, Hash(String, Node))) : Node?
      return node.methods.empty? ? nil : node if i == segments.size
      seg = segments[i]
      last = i == segments.size - 1
      return expr_hit(node, segments, i, variants) if seg == JsRefs::EXPR
      child = node.child?(seg) || (last ? captured_variant(node, seg, variants) : nil)
      child && !child.unrequested? ? templated_hit(child, segments, i + 1, variants) : nil
    end

    # `templated_hit` at a `{expr}` segment: the first captured child it names that the rest of
    # the reference also reaches.
    private def self.expr_hit(node : Node, segments : Array(String), i : Int32,
                              variants : Hash(UInt64, Hash(String, Node))) : Node?
      seg = segments[i]
      last = i == segments.size - 1
      node.children.each do |c|
        next if c.unrequested? || (!last && c.label.includes?('?'))
        next unless JsRefs.segment_matches?(seg, last ? path_part(c.label) : c.label)
        if hit = templated_hit(c, segments, i + 1, variants)
          return hit
        end
      end
      nil
    end

    # A captured child of `node` whose label is `seg` plus a query string, or nil. Indexed per
    # parent on its first miss: a fuzzed `/search` can hold tens of thousands of query variants,
    # and a scan per reference was O(children × references) on every reload.
    private def self.captured_variant(node : Node, seg : String, variants : Hash(UInt64, Hash(String, Node))) : Node?
      index = variants[node.object_id] ||= begin
        by_path = {} of String => Node
        node.children.each do |c|
          next if c.methods.empty? || !c.label.includes?('?')
          by_path[path_part(c.label)] ||= c
        end
        by_path
      end
      index[seg]?
    end

    # The path segments one already-normalized path contributes to the tree — the query
    # string already ridden onto the LAST segment, the target cut at MAX_DEPTH — plus
    # whether that cut happened.
    #
    # Extracted from `add` because `node_path` has to answer with the SAME segments `add`
    # inserts along: the retest diff (`Gori::Diff`) keys its endpoints on `Node#path` and
    # re-derives it per captured target rather than carrying the whole tree, and a second
    # copy of this reduction is exactly how a diff key would stop naming the row the
    # Sitemap tab draws (a trailing slash alone is enough — see the `pop` below).
    private def self.segments_of(path : String) : {Array(String), Bool}
      # Segment the PATH only: an unencoded '/' in a query VALUE (e.g. ?redirect=/a/b)
      # must not fabricate path-tree nodes. The query rides on the leaf so /x?a=1 and
      # /x?a=2 stay distinct endpoints without corrupting the tree.
      qidx = path.index('?')
      path_only = qidx ? path[0...qidx] : path # local, not the `path_part` helper below
      suffix = qidx ? path[qidx..] : ""
      segments = path_only.split('/')
      segments.shift if segments.first? == "" # the mandatory leading-slash empty
      segments.pop if segments.last? == ""    # a trailing slash → same endpoint (normalized)
      # An INTERIOR empty (a literal "//") is kept, so //dup/a stays distinct from /dup/a.
      segments[-1] = "#{segments[-1]}#{suffix}" unless segments.empty? || suffix.empty?
      # The query rode onto the LAST segment above, so a cut target drops its query with
      # the tail it belonged to. That is the same loss as the rest of the tail, and the
      # `truncated` flag is what tells the operator the path is a prefix.
      truncated = segments.size > MAX_DEPTH
      segments = segments[0, MAX_DEPTH] if truncated
      {segments, truncated}
    end

    # The `label` / `path` a path with NO segments lands on: the host's bare root, or the
    # query alone when the request carried one ("/?a=1" arrives here as the label "?a=1").
    private def self.root_leaf(path : String) : String
      (qidx = path.index('?')) ? path[qidx..] : "/"
    end

    private def self.root_path(path : String) : String
      (qidx = path.index('?')) ? "/#{path[qidx..]}" : "/"
    end

    # The `Node#path` a captured target lands on, WITHOUT building a tree — the durable
    # per-endpoint key (`add` stamps exactly this string). Absolute-form targets are
    # reduced first, a trailing slash is dropped, and a target deeper than MAX_DEPTH is
    # cut at the same node `add` would flag `truncated`, so several deep targets can share
    # one answer here exactly as they share one node there.
    def self.node_path(target : String) : String
      path = normalize_path(target)
      segments, _ = segments_of(path)
      return root_path(path) if segments.empty?
      String.build { |io| segments.each { |seg| io << '/' << seg } }
    end

    # The key a path tag is filed under: the exact node path the tree stamps (`node_path`,
    # so trailing-slash removal, query retention and depth cuts all match), from a path an
    # operator typed and may have padded. `gori run sitemap tag` and MCP `set_sitemap_tag`
    # both write with it, and `Store#sitemap_node_exists?` reads with it.
    def self.tag_path(target : String) : String
      node_path(target.strip)
    end

    # An absolute-form target ("https://host/p?q") → its path+query; an origin-form
    # target is returned unchanged. "/" for a bare root.
    def self.normalize_path(target : String) : String
      # `Url.absolute_form?` is the one home for this test, and it is case-INSENSITIVE
      # (RFC 3986 3.1). The hand-rolled pair missed `HTTP://host/p`, which then kept its
      # scheme+authority and got segmented into path nodes named `http:` and `host`.
      return target unless Url.absolute_form?(target)
      uri = URI.parse(target)
      path = uri.path
      path = "/" if path.empty?
      uri.query ? "#{path}?#{uri.query}" : path
    rescue
      target
    end

    # Pin each node's memo from the (host, path) ⇒ tag map (e.g. Store#sitemap_tags).
    # Hosts are matched by their BARE host (`Node#host`), never the origin label: a tag is keyed
    # on (host, path) (V17), so a memo on `/admin` shows under every origin of that host — the
    # scheme and port are not part of its key. Deeper nodes match by their stamped `path`.
    def self.stamp_tags!(hosts : Array(Node), tags : Hash({String, String}, String)) : Nil
      return if tags.empty?
      hosts.each do |h|
        host = h.host
        # Iterative (see post_order): the old `stamp_node_tags` recursed one frame per tree
        # level and overflowed the native stack on a pathologically deep path. Each node's
        # tag depends only on its OWN (host, path), so visit order is irrelevant here.
        #
        # A fold is synthetic: its `path` is "" and so is a HOST row's, so without this
        # guard a host tag would stamp onto every fold under it. Not reachable today
        # (tags stamp before folding at both call sites) — this keeps that ordering from
        # being load-bearing, since CLI text/JSON emit `tag` with no `grouped` guard.
        post_order(h) { |n| n.tag = n.grouped ? nil : tags[{host, n.path}]? }
      end
    end

    # Visit every node in `root`'s subtree exactly once, each node AFTER its whole subtree
    # (post-order), WITHOUT native recursion. The tree transforms below used to recurse one
    # stack frame per tree level, which a single very deep captured/imported path (tens of
    # thousands of segments) overflowed — SIGSEGV — on both the TUI Sitemap poll and
    # `gori run sitemap`; an explicit work-list has no such ceiling. Collect nodes
    # parent-before-child, then yield them in REVERSE — every node precedes its ancestors,
    # so it is handed to the block only after its whole subtree, matching the old
    # `children.each { recurse }; <body>` order. A transform may therefore reshape a node's
    # OWN children when yielded (wrap them in a fold): its descendants are already done, and
    # the new fold node is not in the collected list, so it is never re-visited.
    #
    # PUBLIC because the same ceiling applies to the TUI's own tree walks
    # (`Tui::SitemapView`'s expand-state snapshot/reapply), and a second copy of this
    # work-list next to them is the shape that left five of these walkers recursive after
    # the first fix. One home.
    def self.post_order(root : Node, & : Node ->) : Nil
      order = [root]
      i = 0
      while i < order.size
        order[i].children.each { |c| order << c }
        i += 1
      end
      # Index iteration (not `reverse_each`) keeps `yield` out of a block, which the compiler bars.
      i = order.size - 1
      while i >= 0
        yield order[i]
        i -= 1
      end
    end

    # Fold a node's opaque-id children into one collapsed node per class
    # (`{uuid}`/`{hex}`/`{date}`); siblings that aren't ids stay put. Same synthetic-
    # wrapper shape as `group_sequences!` — the real children keep their literal `path`,
    # so path tags, selection anchors, and endpoint counts are all unaffected.
    #
    # Runs BEFORE group_sequences!. Numerics are deliberately not classified here, so
    # the two passes partition the work instead of competing for the same children.
    def self.fold_templates!(node : Node) : Nil
      # Iterative post-order (see post_order): the old
      # `node.children.each { |c| fold_templates!(c) }` recursed one frame per tree level and
      # overflowed the native stack on a pathologically deep path. Each node is still folded
      # only after its subtree, so it sees a fully-folded child set exactly as before.
      post_order(node) { |n| fold_templates_node!(n) }
    end

    # Fold ONE node's opaque-id children (see fold_templates!). Descend THROUGH a fold — its
    # children are real and may hide further ids — but never re-fold a fold's OWN children,
    # which is what makes the pass idempotent.
    private def self.fold_templates_node!(node : Node) : Nil
      return if node.grouped
      buckets = {} of String => Array(Node)
      node.children.each do |c|
        next if c.grouped
        if cls = template_class(c.label)
          (buckets[cls] ||= [] of Node) << c
        end
      end
      buckets.reject! { |cls, kids| kids.size < template_threshold(cls) }
      return if buckets.empty?
      folded = Set(UInt64).new
      buckets.each_value { |kids| kids.each { |k| folded << k.object_id } }
      rest = node.children.reject { |c| folded.includes?(c.object_id) }
      node.children.clear
      node.children.concat(rest)
      # Sorted so the tree shape is stable regardless of which id was captured first.
      buckets.keys.sort!.each do |cls|
        group = Node.new(cls)
        group.grouped = true
        group.expanded = false
        group.fold_parent = node.path
        group.fold_methods = fold_method_union(buckets[cls])
        buckets[cls].each { |c| group.children << c }
        node.children << group
      end
    end

    # The methods a fold stands in for: the union of its folded children's OWN verbs,
    # first-seen order (entries arrive ORDER BY host, target, so this is deterministic).
    # Only the direct children — a grandchild like /users/<uuid>/orders is its own row.
    private def self.fold_method_union(kids : Array(Node)) : Array(String)
      verbs = [] of String
      kids.each { |k| k.methods.each { |m| verbs << m unless verbs.includes?(m) } }
      verbs
    end

    # Minimum sibling count for a class to fold. An opaque id is self-evidently an id at
    # ANY count; a date is meaningful CONTENT, and collapsing /reports/2026-07-18 with
    # /reports/2026-07-19 would hide a real range — so dates need the same explosion the
    # numeric fold demands before they collapse.
    private def self.template_threshold(cls : String) : Int32
      cls == "{date}" ? SEQUENCE_GROUP_THRESHOLD + 1 : TEMPLATE_GROUP_THRESHOLD
    end

    # A path segment that is self-evidently an opaque id → its placeholder label; nil for
    # a segment that should stay literal.
    #
    # Deliberately does NOT reuse `Url.fold_segment`: its passthrough branch returns the
    # DOWNCASED segment, which is right for crawl-trap dedup but would merge /Users and
    # /users in a display tree. Only the regexes are shared.
    #
    # Numerics are excluded on purpose: `Url::HEX` is /\A[0-9a-f]{12,}\z/i, so a 13-digit
    # ms timestamp or a Snowflake id would classify as {hex} and be stolen from
    # `group_sequences!` — `fold_segment` only escapes that by testing NUM first.
    def self.template_class(label : String) : String?
      # A leaf carries its query on the last segment (see `add`), so classify the path part.
      s = path_part(label)
      return nil if s.empty? # a bare-root request with a query → the leaf label is "?q=1"
      return nil if numeric_label?(s)
      # A captured target is raw bytes off the wire — `Http1.parse_request_head` builds it
      # with `String.new(Bytes)`, which does NOT validate — so a legacy-encoded (EUC-KR,
      # latin-1) or fuzzed path reaches here as invalid UTF-8. PCRE2 RAISES on such a
      # subject rather than returning false, and this runs on the sitemap poll with no
      # rescue between here and the run loop, so one such request tore down the TUI. All
      # three patterns below are ASCII-only, so a non-ASCII segment could never match
      # anyway: the guard is exact, and it also keeps every CJK path off PCRE2 entirely.
      # (`Gori::SafeRegexp` exists for this same reason on the store side.)
      return nil unless s.ascii_only?
      # Size gates next: most real segments ("api", "users") never reach a regex.
      return "{date}" if s.size == DATE_LEN && Discover::Url::DATE.matches?(s) && real_date?(s)
      return "{uuid}" if s.size == UUID_LEN && Discover::Url::UUID.matches?(s)
      return "{hex}" if s.size >= HEX_MIN && Discover::Url::HEX.matches?(s)
      nil
    end

    # `Url::DATE` is only a SHAPE (\d{4}-\d{2}-\d{2}), so `1234-56-78` and `9999-99-99`
    # matched it. Folding those is arguably right — they are opaque ids — but labelling
    # them `{date}` tells the reader something false about the route. Range-check the
    # parts and let a non-date fall through to `{hex}`/literal instead.
    private def self.real_date?(s : String) : Bool
      month = s[5, 2].to_i
      day = s[8, 2].to_i
      1 <= month <= 12 && 1 <= day <= 31
    end

    # Fold a node's pure-numeric children into one collapsed `[1, 2, 3 … +N]` group
    # when they exceed the threshold; non-numeric siblings stay put. Visits deepest-first
    # (post_order) so nested sequences fold too. Sorting by (length, lexicographic) is
    # numeric order without parsing (handles arbitrarily long ids, no overflow).
    def self.group_sequences!(node : Node) : Nil
      # Iterative post-order (see post_order): the old
      # `node.children.each { |c| group_sequences!(c) }` recursion SIGSEGV'd on a very deep
      # tree. Same shared work-list, same per-node transform below.
      post_order(node) { |n| group_sequences_node!(n) }
    end

    # Group ONE node's pure-numeric children (see group_sequences!). Same idempotency guard
    # as fold_templates! — descend through a fold, never re-fold its own children (without
    # this, a {hex} fold of long numerics grows a nested [1000… +N] inside it, and a second
    # call nests one more level).
    private def self.group_sequences_node!(node : Node) : Nil
      return if node.grouped
      # Count first, materialise second. The overwhelming majority of nodes have no numeric
      # children at all, and `select` used to allocate the result Array for every one of them
      # before the threshold check below could reject it — on a tree rebuilt each poll frame.
      count = 0
      node.children.each { |c| count += 1 if !c.grouped && numeric_label?(c.label) }
      return if count <= SEQUENCE_GROUP_THRESHOLD
      numeric = Array(Node).new(count)
      rest = Array(Node).new(node.children.size - count)
      node.children.each do |c|
        (!c.grouped && numeric_label?(c.label)) ? (numeric << c) : (rest << c)
      end
      numeric.sort_by! { |c| p = path_part(c.label); {p.size, p} }
      group = Node.new(group_label(numeric))
      group.grouped = true
      group.expanded = false
      group.fold_parent = node.path
      group.fold_methods = fold_method_union(numeric)
      numeric.each { |c| group.children << c }
      node.children.clear
      node.children.concat(rest)
      node.children << group
    end

    # Fold a node's query-string variants into ONE node per path: `/search?q=widgets` and
    # `/search?q=<script>alert(1)</script>` become a single `search` row standing for both.
    # A tester mapping a surface wants the ENDPOINT once; a fuzzed or paginated listing page
    # otherwise contributes one tree row per payload, and the payload becomes the row label.
    #
    # Same synthetic-wrapper shape as the two id folds — the real children keep their literal
    # `path` (query included), so a tag on `/search?q=1` still stamps and Repeater/open-flow
    # still resolve a concrete captured target through the fold (`first_endpoint`).
    #
    # A SEPARATE axis from `g`/`--no-group` id folding, and deliberately run LAST: the id
    # passes then see exactly the literal children they saw before this existed, so
    # `/items/7?ref=home` still lands in the `[1, 2, 3 …]` run with `/items/7`.
    #
    # Unlike a numeric run there is no count threshold. One query string is already enough to
    # bury the path under a payload, and a query is never route structure — `/search?q=1` is
    # not a different endpoint from `/search`, where `/v1` and `/v2` genuinely are.
    def self.fold_queries!(node : Node) : Nil
      # Iterative post-order (see post_order) for the same stack-depth reason as the id folds.
      post_order(node) { |n| fold_queries_node!(n) }
    end

    # Fold ONE node's query variants (see fold_queries!). Like the id passes: descend THROUGH
    # a fold (its children are real), never re-fold a fold's OWN children — which is what
    # keeps the pass idempotent and keeps the variants inside a `{uuid}`/numeric fold alone
    # (they are already collapsed there).
    private def self.fold_queries_node!(node : Node) : Nil
      return if node.grouped
      groups = {} of String => Array(Node)
      node.children.each do |c|
        next if c.grouped || !c.label.includes?('?')
        (groups[query_group_key(c.label)] ||= [] of Node) << c
      end
      return if groups.empty?
      # Which fold each absorbed child belongs to, by identity.
      folded = {} of UInt64 => String
      # The query-less leaf siblings by label, built once: a per-group `children.find` made
      # this O(groups x children), ~250 ms per reload at the 10k cap on a slug-heavy tree.
      # `||=` keeps the FIRST match, as `find` did.
      bare_leaves = {} of String => Node
      node.children.each { |c| bare_leaves[c.label] ||= c if !c.grouped && c.leaf? }
      groups.each do |key, kids|
        kids.each { |k| folded[k.object_id] = key }
        # The query-LESS sibling joins its own variants, so /search and /search?q=1 are ONE
        # row. Only when it is a LEAF: a path that is also a directory (/api/users, with
        # /api/users/5 under it) would take its whole subtree into the collapsed fold with
        # it — the fold would then HIDE endpoints instead of deduplicating one.
        if bare = bare_leaves[key]?
          kids.unshift(bare)
          folded[bare.object_id] = key
        end
      end
      # Each fold takes the place of its FIRST member, so it sits in the order its siblings
      # already have. Appending the folds after everything else put `export (1 query)` below
      # `rebuild` and a `search` fold after every plain leaf (#1379).
      folds = {} of String => Node
      groups.each { |key, kids| folds[key] = query_fold_node(node, key, kids) }
      kept = [] of Node
      node.children.each do |c|
        if key = folded[c.object_id]?
          fold = folds.delete(key)
          kept << fold if fold
        else
          kept << c
        end
      end
      node.children.clear
      node.children.concat(kept)
    end

    # One query fold (see fold_queries!): a synthetic `grouped` node labelled with the path the
    # variants share, holding them.
    private def self.query_fold_node(node : Node, key : String, kids : Array(Node)) : Node
      group = Node.new(key)
      group.grouped = true
      group.query_fold = true
      group.expanded = false
      group.fold_parent = node.path
      # A query fold's label IS a real path segment, so it also has a real path — the
      # path-only endpoint every variant under it shares. `grouped` still bars a tag from
      # stamping on it (stamp_tags!), because the tag key is the path WITH the query.
      group.path = key == "/" ? "/" : "#{node.path}/#{key}"
      group.fold_methods = fold_method_union(kids)
      kids.each { |c| group.children << c }
      group
    end

    # The path a query-bearing leaf label folds onto. A query on the bare root arrives as the
    # label "?a=1" (see `add`), whose path part is empty — that folds onto the root's own "/"
    # node, which is the label the tree already uses for it.
    private def self.query_group_key(label : String) : String
      key = path_part(label)
      key.empty? ? "/" : key
    end

    # How many of a fold's children carry a query string — what the "(N queries)" chip counts.
    # The absorbed query-less sibling is a child too, and it is not a query variant.
    def self.query_variants(node : Node) : Int32
      node.children.count(&.label.includes?('?'))
    end

    # The path side of a leaf label. `add` appends the query to the LAST segment, so
    # `/items/7?ref=home` arrives here as the label `7?ref=home`. Every classifier has to
    # look past that or an id stops being recognisable the moment it carries a query —
    # which is exactly when a listing page explodes the tree.
    def self.path_part(label : String) : String
      (qi = label.index('?')) ? label[0, qi] : label
    end

    def self.numeric_label?(label : String) : Bool
      s = path_part(label)
      return false if s.empty?
      # Byte loop rather than `each_char.all?`: the block-less each_char returns a CharIterator,
      # which is a CLASS, so that form heap-allocated an iterator per call — and this runs a few
      # times per node on a tree that is rebuilt from scratch on every sitemap poll. ASCII digits
      # are single-byte, and any multi-byte char has all bytes >= 0x80, so a byte test rejects
      # non-digits exactly as the char test did.
      s.each_byte { |b| return false unless 0x30_u8 <= b <= 0x39_u8 }
      true
    end

    # "[1, 2, 3 … +47]" — the first three values then a remainder count.
    def self.group_label(nodes : Array(Node)) : String
      head = nodes.first(3).map { |n| path_part(n.label) }.join(", ")
      nodes.size > 3 ? "[#{head} … +#{nodes.size - 3}]" : "[#{head}]"
    end

    # # of captured endpoints under a node: descendant nodes carrying ≥1 method
    # (= distinct (host, path) pairs, incl. folder-with-methods nodes like /api/users).
    #
    # A QUERY fold counts as ONE, and its children are not visited: they are the same
    # method+path under different query strings, which is precisely what the fold says. An id
    # fold still counts each child, because /users/<a> and /users/<b> ARE distinct endpoints —
    # the count would otherwise disagree with the row it sits on ("/search  (1 path)" while
    # the host claimed three).
    def self.endpoint_count(node : Node) : Int32
      # Iterative (as in post_order): the old recursion spent one frame per tree level and
      # overflowed the native stack on a pathologically deep path — and unlike the fold
      # passes this one runs on EVERY sitemap reload (SitemapView#reload, `gori run sitemap`),
      # so it was the likeliest of the seven walkers to actually be hit. An explicit stack
      # rather than `post_order` because this walk has to PRUNE a subtree, which post_order's
      # collect-then-yield shape cannot express.
      n = 0
      stack = [node]
      while cur = stack.pop?
        if cur.query_fold
          n += 1 unless cur.fold_methods.empty?
          next
        end
        n += 1 unless cur.methods.empty?
        cur.children.each { |c| stack << c }
      end
      n
    end

    # Apply the settings:layout expand-depth policy after build/grouping.
    # depth < 0 → fully expanded (factory default). depth N → nodes with tree-depth < N
    # are expanded (0 = hosts collapsed so only host rows show). Grouped sequence folds
    # stay collapsed (they're noise until the user opens them).
    def self.apply_expand_depth!(hosts : Array(Node), depth : Int32) : Nil
      hosts.each { |h| apply_expand_depth_node!(h, 0, depth) }
    end

    # Explicit stack rather than `post_order`, because this walk threads state DOWN
    # (`node_depth`) instead of combining results up, and post_order carries no depth. Each
    # node's verdict depends only on its own depth, so the visit order is irrelevant — but
    # the native recursion this replaces overflowed the stack on a pathologically deep path,
    # and like `endpoint_count` it runs on EVERY sitemap reload.
    private def self.apply_expand_depth_node!(root : Node, root_depth : Int32, depth : Int32) : Nil
      stack = [{root, root_depth}]
      while entry = stack.pop?
        node, node_depth = entry
        if node.grouped
          node.expanded = false
        elsif depth < 0
          node.expanded = true
        else
          node.expanded = node_depth < depth
        end
        node.children.each { |c| stack << {c, node_depth + 1} }
      end
    end
  end
end

require "./sitemap/tag_filter"
require "./sitemap/coverage"
