# Sitemap tree — ExecContext verb implementations, reopens Gori::Tui::Runner (see
# tui/runner.cr for the event loop, Host facade, overlays, and rendering).
class Gori::Tui::Runner < Gori::Verb::ExecContext
  def sitemap_move(delta : Int32) : Nil
    sitemap_controller.sitemap_move(delta)
  end

  forward sitemap_toggle : Nil,
    sitemap_expand : Nil,
    sitemap_collapse : Nil,
    sitemap_query : Nil,
    sitemap_tag : Nil,
    to: sitemap_controller

  # `⇧E` — the marked paths, else the cursor's host or subtree, as an OpenAPI 3.0.3 document
  # (#1241). The flow set is the tree's own (the `/` query, the scope and hide-static lenses),
  # so the file describes what the tree shows. The path comes from the export popup.
  def sitemap_export(cursor_only : Bool = false, *, confirmed : Bool = false) : Nil
    if !confirmed && sitemap_controller.hidden_marks_card?("EXPORT OPENAPI", "Export", confirm_verb: "export") { |co| sitemap_export(co, confirmed: true) }
      return
    end
    view = sitemap_controller.view
    unless picked = view.export_targets(cursor_only: cursor_only)
      @toast = "select a host or path to export"
      return
    end
    unless filter = view.params_filter
      @toast = "the Sitemap query has no usable terms — fix it (/) before exporting"
      return
    end
    targets, label = picked
    base = if targets.size == 1
             "openapi-#{export_file_label(targets.keys.first)}.json"
           else
             "openapi.json"
           end
    open_export(:openapi, File.join(Dir.current, base)) do |dest|
      sitemap_controller.export_openapi(dest, filter, targets, label)
      true
    end
  end

  # A root's origin as a file-name stem: its authority, so a non-default port is in the name —
  # `openapi-acme.test.json`, `openapi-127.0.0.1_19021.json` — and two ports of one host do not
  # propose the same file.
  private def export_file_label(o : Sitemap::Origin) : String
    Gori::Url.authority(o.scheme, o.host, o.port).scrub.gsub(/[^A-Za-z0-9._-]/, "_")
  end

  # The captured flow behind a Sitemap endpoint, looked up on the row's OWN origin (#1371): a
  # root is one scheme and port, so `/x` under `http://h:19022` must not open the `:19021` flow
  # for the same path. Every Sitemap send/open resolves through here.
  private def sitemap_flow_id(ep : SitemapView::Endpoint) : Int64?
    o = ep[:origin]
    @session.store.representative_flow_id(ep[:host], ep[:method], ep[:target], o.try(&.scheme), o.try(&.port))
  end

  forward sitemap_toggle_grouping : Nil,
    sitemap_toggle_query_fold : Nil,
    sitemap_toggle_js_refs : Nil,
    sitemap_toggle_untested : Nil,
    to: sitemap_controller

  # `sitemap.js-scan` (#1243) — read the captured JS responses and HTML pages behind the tree's
  # own flow set that no scan has read, and store the endpoints they reference. Sends nothing;
  # the result lands as a toast and a rebuilt tree (`SitemapController#drain_js_scan`).
  def sitemap_js_scan : Nil
    unless filter = sitemap_controller.view.params_filter
      @toast = "the Sitemap query has no usable terms — fix it (/) before scanning"
      return
    end
    sitemap_controller.js_scan(filter)
  end

  # --- multi-select marks ---
  forward sitemap_mark_toggle : Nil,
    sitemap_mark_all : Nil,
    sitemap_mark_clear : Nil,
    to: sitemap_controller

  def sitemap_mark_extend(delta : Int32) : Nil
    sitemap_controller.sitemap_mark_extend(delta)
  end

  def sitemap_marked_count : Int32
    sitemap_controller.marked_node_count
  end

  # The cursor row: unchanged, and deliberately NOT routed through the marked-set path below —
  # `selected_endpoint` resolves a `{uuid}` fold to a real descendant, which a mark never needs
  # (a fold can't be marked) and which target_endpoints therefore doesn't do.
  def sitemap_repeater(cursor_only : Bool = false, *, confirmed : Bool = false) : Nil
    if !cursor_only && sitemap_controller.marked_node_count > 0
      if !confirmed && sitemap_controller.hidden_marks_card?("SEND TO REPEATER", "Send", confirm_verb: "send") { |co| sitemap_repeater(co, confirmed: true) }
        return
      end
      return sitemap_repeater_marked
    end
    if route = sitemap_controller.view.selected_route
      sitemap_repeater_route(route)
      return
    end
    if ref = sitemap_controller.view.selected_js_ref
      return sitemap_repeater_js(ref[:host], ref[:path], ref[:origin])
    end
    ep = sitemap_controller.view.selected_endpoint
    unless ep
      @toast = "select an endpoint to send"
      return
    end
    if id = sitemap_flow_id(ep)
      repeater_flow(id)
    else
      @toast = "no captured request for this path — capture it, or use Discover"
    end
  end

  # The cursor endpoint's captured request as a Fuzzer tab. Cursor-only, marks or not: the
  # tab is marked and given payloads by hand before anything is sent.
  def sitemap_fuzz : Nil
    ep = sitemap_controller.view.selected_endpoint
    return (@toast = "select an endpoint to send") unless ep
    if id = sitemap_flow_id(ep)
      fuzzer_controller.fuzz_flow(id)
    else
      @toast = "no captured request for this path — capture it, or use Discover"
    end
  end

  # `a` — put the cursor row into the project scope, through the SAME popup the Project
  # tab's `a` opens, pre-filled from where the cursor sits: a host row seeds a `host` rule,
  # a path row seeds a "host/path" `string` rule (see SitemapView#selected_scope_seed).
  # Pre-filled, not written blind: the form is where you widen "/api/v1" to "/api", flip
  # include→exclude, or bail — and it is the one place scope patterns are validated.
  #
  # Cursor-only even with marks set (SITEMAP_CURSOR_ONLY): the form edits ONE pattern, so
  # a marked set has nothing to mean here.
  def sitemap_scope_add : Nil
    seed = sitemap_controller.view.selected_scope_seed
    unless seed
      @toast = "select a host or path to scope"
      return
    end
    # Reload on success: the tree shows a scope marker per host whenever rules EXIST (lens or
    # not), and with the lens on the rule also re-filters the rows under the cursor.
    open_scope_rule_editor(nil, "include", seed[:match_type], seed[:pattern],
      on_applied: -> { sitemap_controller.reload })
  end

  # Open the bytes behind the cursor row. CROSS-TAB mediator: resolves the tree node through
  # the store, then drives the History controller + detail overlay — exactly the hop
  # `navigate_link_ref` (runner/links.cr) makes from an Issue's RELATED row to its source.
  #
  # Deliberately NOT marked-set aware, unlike sitemap_repeater: a detail overlay shows one
  # flow, so the cursor row is the only thing it could mean. It uses the same
  # `selected_endpoint` resolve, so `o` and `r` never disagree about which path is under
  # the cursor — including a `{uuid}` fold, which both resolve to a real descendant.
  def sitemap_open_flow : Nil
    if route = sitemap_controller.view.selected_route
      return sitemap_open_route(route)
    end
    if ref = sitemap_controller.view.selected_js_ref
      return sitemap_open_js_source(ref[:host], ref[:path], ref[:origin])
    end
    ep = sitemap_controller.view.selected_endpoint
    unless ep
      @toast = "select an endpoint to open"
      return
    end
    unless id = sitemap_flow_id(ep)
      @toast = "no captured request for this path — capture it, or use Discover"
      return
    end
    # The resolve above just saw this id, so only a prune racing between the two reads
    # lands here — say so rather than repeating "no captured request", which would read
    # as "this path was never captured".
    @toast = "that request was pruned since the tree was built" unless show_flow_detail(id)
  end

  # Every captured request under the cursor row, as a History filter the operator can go on
  # editing. It takes the place of the filter that was there, so the toast says which one.
  def sitemap_show_history : Nil
    unless query = sitemap_controller.view.selected_history_query
      route = sitemap_controller.view.selected_route
      @toast = if route.try(&.hash?)
                 "a request never names the # part of the page it came from"
               elsif route
                 "no captured request says it came from this page"
               else
                 "no captured request for this path — capture it, or use Discover"
               end
      return
    end
    history = history_controller.view
    replaced = history.query
    history.set_query(query)
    focus_tab(:history)
    return if replaced.blank? || replaced == query
    @toast = "replaced the History filter: #{DisplayColumns.display_safe(replaced)}"
  end

  # The sighting a JavaScript-only row stands for: the newest one read in CODE, else the newest
  # at all (a route only ever seen commented out is still where it was seen). On the row's own
  # origin (#1371): the sightings are read by host, and `http://h:9090/api` is not the reference
  # under `http://h:8080`.
  private def sitemap_js_sighting(host : String, path : String, origin : Sitemap::Origin?) : Store::JsRefSighting?
    seen = @session.store.js_ref_sightings(host: host, path: path, scheme: origin.try(&.scheme),
      port: origin.try(&.port), limit: 50)
    seen.find { |s| s.flags & JsRefs::FLAG_COMMENT == 0 } || seen.first?
  end

  # `o` on a path only JavaScript names: there is no request to open, so open where the
  # reference was READ — the script's (or page's) flow in History — and say where in it.
  private def sitemap_open_js_source(host : String, path : String, origin : Sitemap::Origin?) : Nil
    unless s = sitemap_js_sighting(host, path, origin)
      @toast = "that reference is gone since the tree was built (its flow was deleted)"
      return
    end
    unless show_flow_detail(s.flow_id)
      @toast = "that script was pruned since the tree was built"
      return
    end
    # The reference sits in the RESPONSE body. The pane is not scrolled to it: a body line is
    # not a display line once the head, pretty-printing and wrap are drawn above and around it,
    # so the toast names the line and byte instead of landing somewhere near them.
    history_controller.view.set_detail_pane_public(:response)
    comment = s.flags & JsRefs::FLAG_COMMENT != 0 ? " (in a comment)" : ""
    @toast = "referenced at line #{s.line}, byte #{s.offset}#{comment}: #{DisplayColumns.display_safe(s.literal)}"
  end

  # `r` on a path only JavaScript names: a BARE GET for it in a new Repeater tab — nothing is
  # sent until ^R. Bare on purpose: copying the page's Cookie/Authorization would carry
  # credentials to a URL nobody visited, and that is the operator's call to make in the editor.
  private def sitemap_repeater_js(host : String, path : String, origin : Sitemap::Origin?) : Nil
    unless s = sitemap_js_sighting(host, path, origin)
      @toast = "that reference is gone since the tree was built (its flow was deleted)"
      return
    end
    sitemap_bare_get(Store::FlowRow.url_of(s.scheme, s.host, s.port, s.target), "js")
    @toast = if s.flags & JsRefs::FLAG_TEMPLATED != 0
               "a GET for a JavaScript reference — replace {expr} before #{shortcut_label("repeater.send")} sends it"
             else
               "a bare GET for a path only JavaScript names — nothing sent; #{shortcut_label("repeater.send")} sends it"
             end
  rescue ex : Gori::Error
    @toast = "can't build a request for that reference: #{ex.message}"
  end

  # `o` on a page no request fetched: the newest request it sent, else the document it ran in,
  # and a word on which of the two it is.
  private def sitemap_open_route(route : PageRoutes::Route) : Nil
    if (id = route.flow_id) && show_flow_detail(id)
      @toast = "the newest request sent from this page"
    elsif (id = @session.store.page_route_document(route)) && show_flow_detail(id)
      @toast = "the document this page ran in"
    else
      @toast = "History holds neither this page's document nor its requests"
    end
  end

  # `r` on a page no request fetched. Bare for `sitemap_repeater_js`'s reason. What the server
  # answers here is the question: the application's shell, or something it was not meant to serve.
  # It is never asked for a hash route, so there is nothing to write for one. Whether a tab opened.
  private def sitemap_repeater_route(route : PageRoutes::Route) : Bool
    if route.hash?
      @toast = "the server never sees what follows #, so there is no request"
      return false
    end
    sitemap_bare_get(route.url, "route")
    @toast = "a bare GET for a page no request fetched — nothing sent; #{shortcut_label("repeater.send")} sends it"
    true
  rescue ex : Gori::Error
    @toast = "can't build a request for that page: #{ex.message}"
    false
  end

  private def sitemap_bare_get(url : String, name : String) : Nil
    built = Repeater::UrlRequest.structured(Repeater::UrlRequest.target(url, expand: false), "GET",
      [] of {String, String}, nil, expand: false)
    text = String.new(built.bytes)
    repeater_controller.repeater_from_request(Env.literal_url(url), text, false, nil, name: name, captured: text)
  end

  # Batch over the marks: one Repeater sub-tab per marked endpoint, capped (BATCH_SUBTAB_CAP)
  # like History's ^R. Nothing is SENT here — a Repeater session only fires on ^R — so this
  # just confirms the sub-tab count.
  #
  # Resolution order matters: every target becomes a flow id FIRST, then the ids are
  # deduplicated. A marked folder and a marked endpoint under it can resolve to the same
  # representative flow, and without the dedup that opens the identical request twice.
  #
  # A marked page no request fetched has no flow, and gets the bare GET it gets from the cursor.
  private def sitemap_repeater_marked : Nil
    view = sitemap_controller.view
    wanted = view.target_keys.size
    found = [] of Int64 | PageRoutes::Route
    view.target_endpoints.each { |ep| sitemap_flow_id(ep).try { |id| found << id } }
    routes = view.marked_routes
    routes.each { |route| found << route unless route.hash? }
    rows = found.uniq
    if rows.empty?
      # Every mark a hash route: the cursor's own answer, which says why there is none.
      if routes.size == wanted
        sitemap_repeater_route(routes.first)
        return
      end
      @toast = "no captured requests for the #{Gori.plural(wanted, "marked path")} — capture them, or use Discover"
      return
    end
    # One flow behind the whole set — a single mark, or N marks that share a representative
    # request — is not a batch: open it straight away, like the cursor row and History's ^R.
    # A mark that found no request is still said.
    if rows.size == 1
      case row = rows.first
      in PageRoutes::Route then return unless sitemap_repeater_route(row) # its own toast says why
      in Int64             then repeater_flow(row)
      end
      missing = wanted - found.size
      @toast = "opened 1 of #{wanted} marked paths — #{missing} #{missing == 1 ? "has" : "have"} no captured request" if missing > 0
      return
    end
    return unless targets = batch_within_cap(rows, "Repeater", subject: "endpoints")
    confirm("SEND TO REPEATER", "Open #{targets.size} endpoints as #{targets.size} Repeater sub-tabs?",
      confirm_label: "open", danger: false) do
      opened = 0
      targets.each { |target| opened += 1 if sitemap_repeater_open(target) }
      # `wanted`, not targets.size, is the denominator: a marked path with no captured request
      # never became a target, and a batch that silently drops it reads as "sent everything".
      @toast = "opened #{opened} of #{Gori.plural(wanted, "marked path")}"
    end
  end

  # One marked row's tab. False when its request was pruned since the resolve, or none can be
  # written for the page: the batch reports it.
  private def sitemap_repeater_open(target : Int64 | PageRoutes::Route) : Bool
    return sitemap_repeater_route(target) if target.is_a?(PageRoutes::Route)
    return false unless @session.store.flow_row(target)
    repeater_flow(target)
    true
  end
end
