# `gori run sitemap` — print the host → path endpoint tree (text, json, paths).
module Gori
  module CLI
    module Run
      @[Subcommand("sitemap", help: [
        {"sitemap", "Print the host → path endpoint tree (text, json, paths)"},
        {"sitemap tag", "Pin/clear/list a free-text memo on a sitemap path"},
        {"sitemap params", "Per-endpoint parameter inventory (names, locations, samples, reflected)"},
        {"sitemap js", "Endpoints referenced in captured JavaScript, and the ones never requested (--scan reads new bundles)"},
        {"sitemap export", "The captured API as an OpenAPI 3.0.3 document (JSON or YAML)"},
      ])]
      private def self.cmd_sitemap(args : Array(String)) : Nil
        # `tag`, `params`, `js` and `export` are reserved as the first positional; a QL query
        # starting with one goes through --query (same convention as `gori run probe`'s subcommands).
        return cmd_sitemap_tag(args[1..]) if args.first? == "tag"
        return cmd_sitemap_params(args[1..]) if args.first? == "params"
        return cmd_sitemap_js(args[1..]) if args.first? == "js"
        return cmd_sitemap_export(args[1..]) if args.first? == "export"
        cmd_sitemap_tree(args)
      end

      # Pin (or clear) a free-text memo on one path — the TUI Sitemap tab's `t`. The tree
      # already READ tags (stamp_tags! below); this is the write side.
      private def self.cmd_sitemap_tag(args : Array(String)) : Nil
        proj = ProjectFlags.new
        host : String? = nil
        path : String? = nil
        tag : String? = nil
        clear = false
        list = false
        format = :text
        format_given = false

        # Both forms this parser serves, because a stray word is as likely on the read as on
        # the write: naming only the write flags told a `--list acme.test` operator to pass
        # --path and --tag, neither of which --list even reads.
        parse_no_positionals(args, "gori run sitemap tag",
          "pass the node as --host H --path P and the memo as --tag TEXT (quote a memo with " \
          "spaces); --list narrows with --host H") do |p|
          p.banner = "Usage: gori run sitemap tag --host=H --path=P --tag=TEXT\n" \
                     "       gori run sitemap tag --list [--host=H] [--format=json]\n\n" \
                     "Pin a free-text memo onto one sitemap path (the same tags the TUI Sitemap\n" \
                     "tab shows). --path is the node path INCLUDING any query string —\n" \
                     "/search?q=1 is a different node from /search. The default tree FOLDS the\n" \
                     "query variants of a path into one row, and that row is synthetic: like a\n" \
                     "{uuid} fold it carries no tag of its own. Pass --no-fold-query (or expand\n" \
                     "the row in the TUI) to see the variant a tag is pinned to.\n" \
                     "A tag is keyed by host+path, not by a flow, so it OUTLIVES 'history clear'\n" \
                     "and re-attaches if that path is captured again; --list finds one whose\n" \
                     "node is not currently in the tree."
          project_options(p, proj, "update")
          p.on("--host=HOST", "Host the path belongs to") { |v| host = v.strip.presence }
          p.on("--path=PATH", "URL path, e.g. /api/users") { |v| path = v.strip.presence }
          p.on("--tag=TEXT", "The memo to pin") { |v| tag = v.strip }
          p.on("--clear", "Remove the tag on --host/--path") { clear = true }
          p.on("--list", "List existing tags instead of setting one") { list = true }
          format_flag(p, [:text, :json], "--list output: text (default, TSV) | json") do |f|
            format = f
            format_given = true
          end
        end

        if list && (path || tag || clear)
          abort "gori run sitemap tag: --list only reads (narrow it with --host); --path, --tag and --clear write a tag"
        end
        if format_given && !list
          abort "gori run sitemap tag: --format/--json only shape --list output; setting or clearing a tag prints nothing to format"
        end

        with_store(resolve_read_project(proj.name, proj.db), read_only: list) do |store|
          if list
            rows = store.sitemap_tags.to_a.sort_by { |(k, _)| k }
            if want = host
              rows = rows.select { |(k, _)| k[0].compare(want, case_insensitive: true).zero? }
            end
            if format == :json
              puts sitemap_tags_json(rows)
              return
            end
            STDERR.puts "no tags" if rows.empty?
            rows.each { |(k, t)| puts sitemap_tag_row(k[0], k[1], t) }
            return
          end
          apply_sitemap_tag(store, host, path, tag, clear)
        end
      end

      # One tag as one TSV line. The memo's hidden characters get named through `term_safe`;
      # a tag is free text — typed here, or set from the TUI or MCP — and printed raw, a newline
      # in it split one tag across two physical lines while a tab invented a fourth column, either
      # of which desyncs host+path from the memo for anything reading this output. A reader that
      # needs the memo byte-for-byte uses `--format json` (sitemap_tags_json) instead.
      private def self.sitemap_tag_row(host : String, path : String, tag : String) : String
        "#{CLI::Output.term_safe(host)}#{CLI::Output.term_safe(path)}\t#{CLI::Output.term_safe(tag)}"
      end

      # `--list --format json`: the `[{host, path, tag}]` array MCP `list_sitemap_tags` returns.
      # JSON escapes a tab or newline itself, so the memo round-trips intact (no term_safe badges).
      private def self.sitemap_tags_json(rows : Enumerable({ {String, String}, String })) : String
        JSON.build do |j|
          j.array do
            rows.each do |(k, t)|
              {
                host: MCP::Serialize.text(k[0]),
                path: MCP::Serialize.text(k[1]),
                tag:  MCP::Serialize.text(t),
              }.to_json(j)
            end
          end
        end
      end

      # Validate the write-side flags and set (or clear) the tag. Split out of cmd_sitemap_tag
      # to keep it under the cyclomatic-complexity bar. Takes the parsed values as ARGUMENTS:
      # in place they are assigned inside OptionParser blocks, so Crystal keeps them nilable
      # and `x || abort` does not narrow them.
      private def self.apply_sitemap_tag(store : Store, host : String?, path : String?,
                                         tag : String?, clear : Bool) : Nil
        # A blank --host/--path arrives here as nil (the parser strips it to `presence`), as MCP
        # `set_sitemap_tag` reads it: an empty host stores a row no tree node can ever carry.
        abort "gori run sitemap tag: --host is required" if host.nil?
        abort "gori run sitemap tag: --path is required" if path.nil?
        abort "gori run sitemap tag: pass --tag=TEXT or --clear" if tag.nil? && !clear
        abort "gori run sitemap tag: --tag and --clear are mutually exclusive" if tag && clear

        key = Sitemap.tag_path(path)
        text = clear ? "" : tag.to_s
        matched = store.sitemap_node_exists?(host, key)
        node = sitemap_derived_node(store, host, key) if matched == false
        busy_abort("gori run sitemap tag", "NOT applied (project busy) — the node is unchanged") unless store.set_sitemap_tag(host, key, text)
        where = "#{CLI::Output.term_safe(host)}#{CLI::Output.term_safe(key)}"
        puts text.empty? ? "Tag cleared on #{where}." : "Tagged #{where}: #{CLI::Output.term_safe(text)}"
        if warning = tag_match_warning(matched, host, key, text, node)
          STDERR.puts "gori run sitemap tag: warning: #{warning}"
        end
      end

      # What the tree draws at a path no captured request reaches, or nil for nothing.
      private def self.sitemap_derived_node(store : Store, host : String, key : String) : String?
        if PageRoutes.at?(store.page_routes[0], host, key)
          "page route (the TUI Sitemap, `gori run sitemap --routes`)"
        elsif JsRefs.unrequested_node?(store, host, key)
          "JavaScript-referenced node (the TUI Sitemap, `gori run sitemap --js-refs`)"
        end
      end

      # The sentence for a tag that could not be confirmed against a captured endpoint, or nil
      # when there is nothing to say. Pure and separate so the three-way answer from
      # `Store#sitemap_node_exists?` reads as three cases rather than as branches inside the
      # command body (which is also what kept its complexity in budget).
      private def self.tag_match_warning(matched : Bool?, host : String, key : String,
                                         text : String, node : String? = nil) : String?
        return nil if text.empty? || matched
        if node
          "no captured endpoint at #{host}#{key} — the tag shows on its #{node}"
        elsif matched.nil?
          "tag stored, but there are more than #{Store::SITEMAP_MAX} captured endpoints so " \
          "it could not be confirmed against one — check with `gori run sitemap`"
        else
          "no captured endpoint at #{host}#{key} — this tag will not show in the tree until " \
          "one exists (check for a typo or a trailing slash)"
        end
      end

      private def self.cmd_sitemap_tree(args : Array(String)) : Nil
        proj = ProjectFlags.new
        query : String? = nil
        limit = Store::SITEMAP_MAX
        in_scope = false
        hide_static = false
        group = true
        fold_query = true
        js_refs = false
        routes = false
        untested = false
        format = :text
        lenient = false
        strict = false

        neg_terms, opt_args = prepare_query_args(args)
        positional = parse_args(opt_args, "gori run sitemap") do |p|
          p.banner = "Usage: gori run sitemap [QL query] [options]\n\n" \
                     "Print the deduplicated host → path endpoint tree built from the captured flows.\n" \
                     "By default the query-string variants of one path fold into a single row\n" \
                     "(/search?q=1 + /search?q=2 → /search); --no-fold-query lists them separately."
          project_options(p, proj, "read")
          p.on("-qQL", "--query=QL", "Filter endpoints with a QL query (host: method: path: status: scheme: …), plus the tree's own tag: (a path memo; -tag: excludes)") { |v| query = once(query, v, "-q/--query") }
          p.on("-nN", "--limit=N", "Max distinct endpoints to scan (default #{Store::SITEMAP_MAX})") { |v| limit = parse_count(v, "--limit") }
          p.on("--in-scope", "Only hosts in the project's configured scope") { in_scope = true }
          p.on("--hide-static", "Leave out static assets — images, fonts, media (the TUI's hide-static lens; same as -q -static:true)") { hide_static = true }
          p.on("--no-group", "Don't fold path-param ids (/users/<uuid>, /users/1,2,3…)") { group = false }
          p.on("--lenient", "Don't refuse a query naming an unknown field — search that token as text (old behaviour)") { lenient = true }
          p.on("--strict", "Refuse a query with a term QL would drop (an invalid value) instead of warning — MCP's strict:true") { strict = true }
          # A SEPARATE axis from --no-group: query folding is about one endpoint requested
          # many ways, id folding about many endpoints sharing a route. Overloading --no-group
          # to mean both would make "show me every literal id" also dump every fuzz payload.
          p.on("--no-fold-query", "Don't fold query-string variants (/search?q=1, /search?q=2) onto their path") { fold_query = false }
          p.on("--untested", "Only endpoints with no recorded flow from #{FlowSource::Kind.active.join("/", &.token)} and no saved fuzz run (unrecorded, unsaved sweeps leave no trace)") { untested = true }
          p.on("--js-refs", "Also draw the endpoints captured JavaScript references and nobody requested (see `sitemap js --scan`)") { js_refs = true }
          p.on("--routes", "Also draw the pages a client was on that no captured request fetched (a single-page app's own navigation, read from Referer and from the DOM hooks)") { routes = true }
          format_flag(p, [:text, :json, :paths], "Output: text (default tree) | json | paths") { |f| format = f }
        end
        # Accept a positional QL too ("gori run sitemap host:api" / "-status:404"), mirroring
        # history's `/` bar. Shared with history through `compose_history_query` rather than
        # re-spelled: the local `query ||= (positional + neg_terms).join` this replaces threw both
        # halves away whenever --query was given, so `sitemap --query='host:x' '-path:/drop'`
        # printed the /drop endpoint the term excluded — a silently BROADER tree, with nothing on
        # STDERR to say a term had gone.
        query, dropped = Run.compose_history_query(query, positional, neg_terms)
        Run.warn_dropped_query_terms("sitemap", dropped)
        if err = Run.reserved_query_verb_error(positional, "sitemap", ["tag", "params", "js", "export"], "tag, params, js, export")
          abort err
        end
        query, tags = sitemap_tree_query(query, lenient)

        # Parse/validate the QL BEFORE opening the store: abort skips ensure blocks, so a
        # bad query must not leave a store handle open.
        filter = sitemap_filter(query, strict)

        store = open_store(resolve_read_project(proj.name, proj.db), read_only: true)
        # A `scope:` term needs the project's scope rules, which are in the store that just
        # opened — so the one term this command cannot compile before the open is recompiled
        # after it. Only when the query actually names the field: nothing else about the filter
        # depends on the lens, so a query without it must not pay a read or a second parse. The
        # validation above already refused everything a query can be refused for, under
        # `QL::SCOPE_SHAPE_ONLY`, which classifies `scope:` terms identically.
        if (q = query) && QL.uses_scope?(q)
          lens = Scope.ql_lens(store)
          filter = QL.parse(q, scope: lens)
          # `--in-scope` on THIS command is host-level and the term is per-flow, so the second
          # note is about two different questions composing rather than one repeated — which is
          # exactly what an operator looking at an empty tree needs to hear.
          Run.scope_query_notes(q, lens, in_scope).each { |n| STDERR.puts "gori run sitemap: #{n}" }
        end
        # `--hide-static` is per-FLOW, unlike `--in-scope` here: it joins the flow filter the tree is
        # built from, exactly as the TUI's lens joins `flow_filter_of`, so a host survives it with
        # only its non-static endpoints. Explicit, never read from the TUI's persisted toggle.
        lens = hide_static ? QL.hide_static : QL::EMPTY
        filter = QL.and(filter, lens)
        hosts, truncated = begin
          collect_sitemap(store, filter, limit, in_scope, group, fold_query,
            js_refs: js_refs, routes: routes, query: query.to_s, lens: lens, tags: tags, untested: untested)
        rescue ex
          failed_abort("gori run sitemap: query #{query.inspect} failed: #{ex.message}")
        ensure
          store.close
        end

        emit_sitemap(hosts, format, truncated, limit, query, untested)
      end

      # A tree query's QL half and its `tag:` terms. `tag:` is the tree's own field, not QL's
      # (`Sitemap.split_tag_terms`, the same cut the TUI bar and MCP `list_sitemap` make): it is
      # cut out first, so the unknown-field refusal and the compile only ever see the QL half,
      # which is nil when nothing but tag terms was typed.
      private def self.sitemap_tree_query(query : String?, lenient : Bool) : {String?, Sitemap::TagTerms}
        tags = Sitemap.split_tag_terms(query.to_s)
        Run.refuse_unknown_query_fields("sitemap", tags.ql, lenient)
        {tags.ql, tags}
      end

      # QL.parse + the same un-compilable-query rejection as history (a non-blank query
      # collapsing to EMPTY would silently dump every endpoint).
      private def self.sitemap_filter(query : String?, strict : Bool = false) : QL::Filter
        return QL::EMPTY unless q = query
        # Shape-only: this runs before the store is open (see the caller), and a `scope:` term
        # compiles to a real clause under either lens. `scope:` on this command is per-FLOW,
        # which is NOT what `--in-scope` asks here (whole hosts, via `host_in_scope?` — see
        # `collect_sitemap`); both are available and they are different questions.
        filter = QL.parse(q, scope: QL::SCOPE_SHAPE_ONLY)
        # Both halves — an unrecognized field is dropped and BROADENS the tree. See
        # Run.warn_query_terms.
        Run.warn_query_terms("sitemap", q, strict)
        if !q.strip.empty? && filter == QL::EMPTY
          Run.usage_abort("gori run sitemap: query #{q.inspect} did not match any field (check syntax, e.g. host:example.com method:POST path:/api status:>=500)", "QUERY_SYNTAX")
        end
        filter
      end

      # Build + post-process the tree from the open store in the SAME ORDER as
      # SitemapView#reload (build → tags → tag filter → scope → id folds → query fold → counts). The scope step
      # differs by design: --in-scope filters whole hosts via Scope#host_in_scope?,
      # which evaluates the rules regardless of the TUI's persisted `s` enabled flag
      # (an explicit --in-scope is the opt-in). That host-level gate is coarser than
      # the TUI lens's per-flow SQL filter and conservative on url-level includes.
      private def self.collect_sitemap(store : Store, filter : QL::Filter, limit : Int32,
                                       in_scope : Bool, group : Bool, fold_query : Bool, *,
                                       js_refs : Bool = false, routes : Bool = false, query : String = "", lens : QL::Filter = QL::EMPTY,
                                       tags : Sitemap::TagTerms? = nil, untested : Bool = false) : {Array(Sitemap::Node), Bool}
        entries = store.sitemap_origin_entries(filter, limit, raise_on_error: true)
        # Measured HERE, on the raw read, and not after the folds: every step below collapses
        # rows, so by the time the tree exists the cut is invisible. Same test as
        # `Diff::Snapshot` (`rows.size >= limit`) — the read is capped, not cursored, so a
        # group that lost the cut is not on a later page, it is simply absent.
        truncated = entries.size >= limit
        coverage = Sitemap::Coverage.load(store)
        tested = untested ? coverage.reject_tested!(entries) : Set(Sitemap::Coverage::PathKey).new
        hosts = Sitemap.build(entries)
        # Right after the build, before tags, as SitemapView#apply_reload does. References not
        # under a query (one is not a flow the query can judge — `JsRefs.attach!`). --in-scope
        # below then drops a host's references with the host.
        scope = Scope.load(store) if js_refs || in_scope
        picked = attach_sitemap_routes(store, hosts, query, entries, lens, truncated, untested ? coverage : nil) if routes
        attach_sitemap_js_refs(store, hosts, scope, !query.blank?, tested) if js_refs
        Sitemap.stamp_tags!(hosts, store.sitemap_tags)
        Sitemap.filter_by_tags!(hosts, tags.positives, tags.negatives) if tags
        if in_scope && scope
          STDERR.puts "gori run sitemap: --in-scope, but no scope rules are configured — nothing is in scope" unless scope.configured?
          # The BARE host: a root's label is its origin (`https://h:8443`), and a host rule
          # carries no scheme or port (#1371).
          hosts.select! { |h| scope.host_in_scope?(h.host) }
        end
        # Of the hosts the tags and the scope left.
        sitemap_unseen_notice(hosts, picked).try { |note| STDERR.puts "gori run sitemap: #{note}" }
        fold_sitemap!(hosts, group, fold_query)
        # After every fold, so a query fold carries its path's coverage.
        coverage.stamp!(hosts)
        hosts.each { |h| h.endpoints = Sitemap.endpoint_count(h) }
        {hosts, truncated}
      end

      private def self.fold_sitemap!(hosts : Array(Sitemap::Node), group : Bool, fold_query : Bool) : Nil
        if group
          # Opaque ids first, then numeric runs — mirrors SitemapView#reload.
          hosts.each { |h| Sitemap.fold_templates!(h) }
          hosts.each { |h| Sitemap.group_sequences!(h) }
        end
        # Queries LAST and on their own switch, so the id passes above see the literal
        # children they always did (/items/7?ref=home still joins the /items/7 numeric run).
        hosts.each { |h| Sitemap.fold_queries!(h) } if fold_query
      end

      # `--routes`: the pages no request fetched and `query` matches onto the tree built from
      # `entries`, or a note saying why none are. The rest is `PageRoutes.pick`'s, returned.
      private def self.attach_sitemap_routes(store : Store, hosts : Array(Sitemap::Node), query : String,
                                             entries : Array(Store::SitemapOriginEntry), lens : QL::Filter,
                                             cut : Bool, untested : Sitemap::Coverage?) : PageRoutes::Picked?
        unless filter = PageRoutes.filter(query, Scope.load(store))
          STDERR.puts "gori run sitemap: --routes draws nothing under this query: #{PageRoutes.unanswered_note(query)}"
          return nil
        end
        picked = PageRoutes.pick(store, filter, entries, lens, cut: cut, untested: untested, raise_on_error: true)
        STDERR.puts "gori run sitemap: --routes kept the newest #{Store::PAGE_ROUTES_MAX} pages read from Referer only" if picked.capped
        PageRoutes.attach!(hosts, picked)
        picked
      end

      # The applications in the tree that only the DOM hooks can list the screens of, or nil.
      private def self.sitemap_unseen_notice(hosts : Array(Sitemap::Node), picked : PageRoutes::Picked?) : String?
        return nil unless picked
        unseen = hosts.compact_map(&.origin).select { |o| picked.unseen.includes?(o.key) }
        PageRoutes.unseen_note(unseen).try { |note| "#{note}. Capture with --dom-hooks to list them" }
      end

      # `--js-refs`: the stored references onto the built tree, or a note saying why none are —
      # not under a query (a reference is not a flow the query can match), and not before any
      # scan. Split out of `collect_sitemap` for the complexity bar.
      private def self.attach_sitemap_js_refs(store : Store, hosts : Array(Sitemap::Node), scope : Scope?,
                                              narrowed : Bool, tested : Set(Sitemap::Coverage::PathKey)) : Nil
        if narrowed
          STDERR.puts "gori run sitemap: --js-refs draws nothing under a query — a JavaScript reference is not a flow the query can match"
          return
        end
        if store.js_scanned_count(JsRefs::VERSION) == 0
          STDERR.puts "gori run sitemap: --js-refs, but no JavaScript has been scanned yet — run `gori run sitemap js --scan`"
        end
        nodes, capped = store.js_ref_nodes
        STDERR.puts "gori run sitemap: --js-refs read the first #{Store::SITEMAP_MAX} referenced endpoints only" if capped
        JsRefs.attach!(hosts, Sitemap::Coverage.untested_refs(nodes, tested), scope, lens: false)
      end

      # The sentence for a tree built off a capped read, or nil when the read was complete.
      # Pure and separate for the same reason `tag_match_warning` is: a capped read is the one
      # thing this tree must not be silent about, because the per-host `(N paths)` header is
      # counted off whatever survived the cut — so a truncated run makes a POSITIVE and wrong
      # claim about the project's endpoints. The cap counts 6-column transport keys (see
      # `Store#sitemap_node_exists?`), which multiply past the default long before the collapsed row
      # count suggests, so this fires on real engagements rather than on a pathological one.
      private def self.sitemap_truncation_notice(truncated : Bool, limit : Int32) : String?
        return nil unless truncated
        "TRUNCATED — the scan stopped at the --limit of #{limit} endpoint keys, so hosts are " \
        "missing and every '(N paths)' count is a count of the partial read, not of the " \
        "project. Raise -n/--limit or narrow the query."
      end

      # Results → STDOUT; the empty-state and truncation notes → STDERR (STDOUT-purity). JSON
      # always emits a (possibly empty) array so scripts get valid JSON either way.
      private def self.emit_sitemap(hosts : Array(Sitemap::Node), format : Symbol,
                                    truncated : Bool, limit : Int32, query : String? = nil, untested = false) : Nil
        if note = sitemap_truncation_notice(truncated, limit)
          STDERR.puts "gori run sitemap: #{note}"
        end
        return puts CLI::Output.sitemap_json(hosts) if format == :json
        # Pages and JavaScript references are no endpoints, so a tree of nothing else has no `paths`.
        text = format == :paths ? CLI::Output.sitemap_paths(hosts) : CLI::Output.sitemap_text(hosts)
        if text.empty?
          STDERR.puts "no endpoints (capture some traffic, or relax --in-scope / --hide-static#{untested ? " / --untested" : ""} / the query)"
          if hint = query.try { |q| QL.searched_as_text_hint(q) }
            STDERR.puts "gori run sitemap: #{hint}"
          end
        else
          print text
        end
      end
    end
  end
end
