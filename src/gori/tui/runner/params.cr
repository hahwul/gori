# Params (the per-endpoint parameter inventory, #1231) — ExecContext verb implementations,
# reopens Gori::Tui::Runner (see tui/runner.cr for the event loop, Host facade, overlays,
# and rendering).
class Gori::Tui::Runner < Gori::Verb::ExecContext
  private def params_controller : ParamsController
    target_controller.params
  end

  # ↑ at the top row leaves for the sub-tab strip, like Diff's list and every other list pane.
  def params_move(delta : Int32) : Nil
    view = params_controller.view
    return request_focus(:subtabs) if delta < 0 && view.at_top?
    view.move(delta)
  end

  def params_run : Nil
    params_controller.run
  end

  def params_toggle_headers : Nil
    params_controller.toggle_all_headers
    @toast = params_controller.view.all_headers? ? "params: all headers" : "params: standard headers left out"
  end

  def params_clear_target : Nil
    params_controller.set_target(nil)
  end

  def params_filter : Nil
    params_controller.start_filter
  end

  def params_copy_names : Nil
    params_controller.copy_names
  end

  def params_export : Nil
    params_controller.export_wordlist
  end

  def params_rows_shown? : Bool
    @active_tab == :target && target_controller.params_active? &&
      !params_controller.view.selected_row.nil?
  end

  def params_targeted? : Bool
    @active_tab == :target && target_controller.params_active? && !params_controller.view.target.nil?
  end

  # The Sitemap's `p`: Params narrowed to the cursor row — its host, or the endpoint paths
  # under it.
  def sitemap_params : Nil
    unless t = sitemap_controller.view.selected_params_target
      @toast = "select a host or path first"
      return
    end
    target_controller.select_params(t)
    @focus = :body
  end

  # The row's flow was pruned, or a History clear gave its id to another request.
  private def params_gone : String
    "that request is gone since the scan — rescan (#{shortcut_label("params.run")})"
  end

  # CROSS-TAB: the row's NEWEST carrying flow in the History detail — the hop
  # `sitemap_open_flow` makes, by id rather than by a representative-flow lookup, since the
  # inventory already knows which flows carried the name.
  def params_open_flow : Nil
    unless row = params_controller.view.selected_row
      @toast = "select a parameter first"
      return
    end
    if (id = params_controller.carrying_flow_id(row)) && history_controller.view.open_detail_id(id, @session.store)
      @active_tab = :history
      @focus = :body
      @overlay = OverlayKind::Detail
    else
      @toast = params_gone
    end
  end

  # CROSS-TAB: the row's newest carrying flow as a Fuzzer tab, with this parameter's value
  # already marked: the row names what to sweep, so the tab opens one payload set from a run.
  def params_fuzz : Nil
    row = params_controller.view.selected_row
    return (@toast = "select a parameter first") unless row
    id = params_controller.carrying_flow_id(row)
    return (@toast = params_gone) unless id
    fuzzer_controller.fuzz_flow(id, param: row.name)
  end

  # CROSS-TAB: mine the row's endpoint (its newest carrying flow as the base request), with
  # the names seen on the origin's OTHER endpoints tested first. Its own names are left out on
  # purpose — Miner skips a name the base request already carries (`already-in-request`).
  # Seeded as a History mine is (`seed_mine_names`): an origin-wide read, since the on-screen
  # report holds only a narrowed target's subtree (and a prefix `/orders` also `/orders-archive`).
  def params_mine : Nil
    unless row = params_controller.view.selected_row
      @toast = "select a parameter first"
      return
    end
    seed = params_controller.carrying_flow_id(row).try { |id| miner_controller.build_seed_from_flow(id) }
    unless seed
      @toast = params_gone
      return
    end
    seed_mine_names(open_mine_config(seed))
  end
end
