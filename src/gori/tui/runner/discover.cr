# Discover (spider + dir-brute) — ExecContext verb implementations, reopens Gori::Tui::Runner (see
# tui/runner.cr for the event loop, Host facade, overlays, and rendering).
class Gori::Tui::Runner < Gori::Verb::ExecContext
  # Seed a discovery run from the selected Sitemap node — offering the path subtree AND the
  # host root as start-target choices in the config popup.
  def sitemap_discover : Nil
    view = sitemap_controller.view
    ep = view.selected_endpoint
    unless ep
      @toast = "select a host or path to discover"
      return
    end
    # The origin is the ROW's — a Sitemap root is one scheme + host + port (#1371) — so a host
    # row, which has no flow of its own, starts where its traffic went (#1372: the fallback
    # here was `https://<host>`, so a host captured on `http://h:19011` was crawled on port
    # 443). A row without one (never, for a tree built from origins) falls back to a real
    # captured flow's origin, and with neither the run is refused rather than aimed at a
    # guessed port. The scan target is the CONTAINER — on a `{uuid}` row the user means
    # "discover under /users", not "brute-force under this one uuid". Both are identity on a
    # normal node, so nothing changes off a fold.
    origin = ep[:origin].try(&.label) ||
             sitemap_flow_id(ep).try { |i| @session.store.flow_row(i).try(&.url) }
               .try { |u| Discover::Url.parse(u).try { |p| Discover::Url.origin(p) } }
    unless origin
      @toast = "no captured origin for #{ep[:host]} — capture a request to it first"
      return
    end
    target = view.selected_endpoint(:container).try(&.[](:target)) || ep[:target]
    # A compact row also offers the folders it folds (`/api/v1/users` → `/api/v1/`, `/api/`).
    open_discover_config(build_discover_seed(origin, [target] + view.selected_chain_paths))
  end

  # Marks (#442) enrich this WITHIN one host: the config popup's start-target list becomes the
  # union of the marked flows' paths, so "mark five endpoints, then pick which to spider under"
  # works. It stays deliberately SINGLE-HOST — one popup chooses one start target from one
  # host's path list, and the header-reuse confirm it raises is nested over that popup
  # (return_to: :discover_config), so neither generalises to M hosts without either M stacked
  # popups or silently discarding the target the user picked. Multi-host marks are refused with
  # a toast and fall back to the cursor row.
  def history_discover : Nil
    ids = history_target_flow_ids
    return if !ids.empty? && history_hidden_marks_gate?("DISCOVER", "Discover from") { history_discover }
    # flow_row, not get_flow: all this needs per flow is the URL, and get_flow would pull the
    # full request+response bodies for every mark — up to a whole page after ⇧T — most of which
    # this then throws away. Only the ONE header donor below is loaded in full.
    parsed = ids.compact_map do |id|
      @session.store.flow_row(id).try { |row| Discover::Url.parse(row.url).try { |p| {id, p} } }
    end
    if parsed.empty?
      @toast = ids.empty? ? "select a flow to discover" : "flow has no discoverable URL"
      return
    end
    # By ORIGIN, not host: h:8080 and h:9090 are two services, and merging them would
    # seed the first one with the other's paths.
    hosts = parsed.map { |(_, p)| Discover::Url.origin(p) }.uniq!
    if hosts.size > 1
      # Narrow to the PRIMARY target's host — the cursor row when it is itself a target, else the
      # oldest mark. Not `parsed.first`: that is display order, so which host survived would flip
      # with a history_list_order change, and the toast below promises the cursor row.
      @toast = "marked flows span #{hosts.size} origins — discover runs one origin at a time"
      primary = history_controller.primary_target_flow_id
      keep = parsed.find { |(id, _)| id == primary } || parsed.first
      parsed = parsed.select { |(_, p)| Discover::Url.origin(p) == Discover::Url.origin(keep[1]) }
    end
    donor_id, first = parsed.find { |(id, _)| id == history_controller.primary_target_flow_id } || parsed.first
    open_discover_config(build_discover_seed(Discover::Url.origin(first),
      parsed.map { |(_, p)| p.path }))
    # One donor for the reused auth/cookie headers — the confirm is nested over the config
    # popup and can't loop, so the first marked flow supplies them. This is the only full
    # detail load on this path.
    if donor = @session.store.get_flow(donor_id)
      offer_flow_headers(donor_id, donor.request_head)
    end
  end

  # With no run selected, ^R opens the config popup on a typed URL: a target gori has not
  # captured yet needs no detour through History.
  def discover_run : Nil
    return open_discover_config(DiscoverSeed.typed) unless discover_controller.view.current
    discover_controller.discover_run
  end

  forward discover_stop : Nil,
    discover_toggle_pause : Nil,
    to: discover_controller

  def discover_has_run? : Bool
    !discover_controller.view.empty?
  end

  def discover_prev_run : Nil
    discover_controller.view.move_run(-1)
  end

  def discover_next_run : Nil
    discover_controller.view.move_run(1)
  end

  forward discover_dismiss : Nil,
    discover_filter : Nil,
    to: discover_controller

  # Open the bytes behind the selected finding. CROSS-TAB mediator, and deliberately the SAME
  # hop `sitemap_open_flow` makes from the neighbouring sub-tab: the run recorded the request
  # it framed and the response the origin sent, the controller persisted them as an ordinary
  # flow, and this drives the History controller + detail overlay to show it. The detail
  # overlay's own navigation is gated on `@active_tab == :history`, so the tab switch is part
  # of opening it, not a flourish — `esc` comes back out to History's list.
  def discover_open_flow : Nil
    return unless id = discover_controller.open_flow_target
    # The row carries an id the persist batch committed, so only a prune (or a retention
    # sweep) between then and now lands on the miss branch. Say that, rather than "nothing
    # captured".
    open_flow_detail(id, "that request was pruned since the run recorded it")
  end

  # Drive the History controller and raise its detail overlay for one flow id, or toast
  # `missing` when the row is gone and the caller supplied a message.
  #
  # Shared because the Activity pane makes the same hop for an event carrying a `flow_id`, and
  # the three fields it sets are not independent: the detail overlay's own navigation is gated
  # on `@active_tab == :history`, so a second copy that drifts breaks the arrows silently
  # rather than loudly. Lives here, on the Runner, because the tab switch and the overlay are
  # the shell's to set — a controller cannot write either.
  def open_flow_detail(id : Int64, missing : String? = nil) : Bool
    if history_controller.view.open_detail_id(id, @session.store)
      goto_tab(:history)
      @overlay = OverlayKind::Detail
      true
    else
      status(missing) if missing
      false
    end
  end

  def goto_discover : Nil
    focus_tab(:target)
    target_controller.select_discover
  end
end
