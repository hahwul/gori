# History views (#776) — ExecContext verb implementations; reopens Gori::Tui::Runner (see
# tui/runner.cr for the event loop, Host facade and overlays).
#
# A view is a named QL query the History list ANDs over the filter bar, the way the `s` scope
# lens does. `SavedViews` owns the model and the two stores; what lives here is the TUI's whole
# editing surface for them, and it is deliberately overlays-only — no tab, no form.
#
# The editing model is "the filter bar IS the editor". A view is BORN from a filter the operator
# already typed and can see (`+ Save current filter…`), and it is edited by loading it back into
# that same bar (`^E`) and re-saving under the same name. That is why there is no query field
# anywhere here: a second place to write a QL query would be a second place for it to be wrong,
# with none of the bar's completion, highlighting or live row count.
class Gori::Tui::Runner < Gori::Verb::ExecContext
  # The `+ Save current filter as a view…` row's index. Negative so it can never collide with a
  # position in the merged list.
  VIEW_ROW_SAVE = -1
  # The hide-static toggle row (#1239). Negative for the same reason, and FIRST on the card.
  VIEW_ROW_STATIC = -2

  # Every row index that is not a view: the toggle and the save row. `view_at` answers nil for
  # both, and ^X/^E refuse both by name.
  private def view_row_action?(i : Int32) : Bool
    i < 0
  end

  # `v` — the picker. A `LibraryPicker` for the same reason the session-slot picker is one: it
  # is exactly that shape, a filterable name + detail list whose actions the open-site injects.
  # The detail column carries each view's QL, because "what am I looking at" is a question about
  # the query, not the name.
  def open_history_view_picker : Nil
    store = @session.store
    views = SavedViews.merged(store)
    active = history_controller.view.active_view
    bar = history_controller.view.query
    rows, selected = view_rows(views, active, bar)
    lp = LibraryPicker.new("HISTORY VIEW", rows, "view", "activate")
    # Open ON the view that is on. This card is a MODE selector, not a "load one of your saved
    # recipes" library like the Decoder's and the Rewriter's — the two the picker was built for,
    # where nothing is currently loaded and row 0 is the only honest place to start. Here there
    # always IS a current answer, so parking the cursor on row 0 made ↑/↓ step from somewhere the
    # operator is not, and made `●` something they had to go find. `views` and the rows are built
    # in the same order, so the array index IS the visual position on a card with no filter typed
    # yet — plus one for the hide-static row above them.
    lp.set_selected(selected)
    install_view_hooks(lp, views, bar)
    open_overlay(lp)
  end

  # ↵/^X/^E against `views`, the array the card's rows were built from. One installer for the
  # open-site and for `delete_view`, which rebuilds the rows and must re-point all three.
  private def install_view_hooks(lp : LibraryPicker, views : Array(SavedViews::View), bar : String) : Nil
    lp.on_commit = -> {
      # Index against the SAME array the rows were built from, and re-resolve by KEY rather than
      # trusting the position: the two stores can be edited from the CLI, from MCP or by a peer
      # between this card opening and ↵, and activating "whatever is fourth now" would filter by
      # a view the operator never saw.
      if i = lp.selected_index
        case i
        when VIEW_ROW_STATIC then toggle_static_assets
        when VIEW_ROW_SAVE   then open_view_save(bar)
        else                      activate_view(view_at(views, i))
        end
      end
      true
    }
    lp.on_delete = ->(i : Int32) { delete_view(lp, i, views) }
    lp.on_edit = ->(i : Int32) { edit_view_query(i, view_at(views, i)) }
  end

  # The hide-static lens (#1239) — the picker's top row, a `static:hidden` chip, and `␣Zs` on
  # History and the Sitemap all land here. The shape of `scope_toggle_lens`, with the refusal
  # rule of `activate_view`: a write the store refused changes nothing on screen either, since
  # a lens the next restart forgets is a lens the operator cannot trust.
  def toggle_static_assets : Nil
    store = @session.store
    # Flipped from what the PROJECT holds, not from this TUI's copy: a peer gori on the same
    # project may have changed it since, and "the opposite of a stale value" is a write neither
    # operator meant.
    hide = !StaticAsset.hidden?(store)
    unless StaticAsset.set_hidden(store, hide)
      @toast = "static assets NOT #{hide ? "hidden" : "shown"} — the project store is busy or unwritable"
      return
    end
    history_controller.view.set_hide_static(hide)
    sitemap_controller.view.set_hide_static(hide)
    history_controller.view.reload(store)
    sitemap_controller.reload if @active_tab == :target && target_controller.sitemap_active?
    params_controller.run if @active_tab == :target && target_controller.params_active?
    # Name the way back that works WHERE the operator is: the Sitemap has no `v` picker.
    back = @active_tab == :target ? Hotkeys.menu_chip(@session.registry, "sitemap.toggle-static") : "v"
    @toast = hide ? "static assets hidden (images, fonts, media) — #{back} shows them" : "static assets shown"
  end

  # One row per view, plus the save row when there is a filter to save. The `●` marker and the
  # G/P/· scope badge are the two things the list has to answer at a glance: which one is on,
  # and which store it would be edited in.
  private def view_rows(views : Array(SavedViews::View), active : SavedViews::View?,
                        bar : String) : {Array(LibraryPicker::Row), Int32}
    # FIRST, above the views: it is not one of them. A view is exclusive — picking one drops
    # the last — while this row stacks over whichever view is on, so it reads as a switch on the
    # card rather than as a sixth choice between the others. The detail names the rule, because
    # "static" is a judgement the operator should see before trusting it with their list.
    hidden = StaticAsset.hidden?(@session.store)
    rows = Array(LibraryPicker::Row).new(views.size + 2)
    selected = nil
    rows << LibraryPicker::Row.new(VIEW_ROW_STATIC,
      # `[x]`/`[ ]`, the checkbox every other toggle row in gori draws (Compact, the Miner
      # config), so the row reads as a switch rather than as a seventh view to pick.
      hidden ? "[x] Hide static assets" : "[ ] Hide static assets",
      "-static:true · images, fonts, media; svg/css/js and errors stay")
    views.each_with_index do |v, i|
      detail = v.narrowing? ? v.query : "everything — no source term"
      # The scope badge only where there IS a store to name. A builtin's `·` beside the
      # separators rendered as `· · ·`, which reads as a formatting bug rather than as "this one
      # ships with gori" — and "ships with gori" is already what having no badge says.
      detail = "#{v.badge} · #{detail}" unless v.builtin?
      if active_view_matches?(v, active)
        # The static toggle comes first. Keep the first match on duplicate ids.
        selected ||= i + 1
        detail = "● active · #{detail}"
      end
      rows << LibraryPicker::Row.new(i, v.name, detail)
    end
    # Only when the bar HAS something to save. An entry that opens a name prompt for an empty
    # query would only ever end in a refusal, and it is the operator's own filter — not a menu
    # item — that makes the action available.
    unless bar.blank?
      rows << LibraryPicker::Row.new(VIEW_ROW_SAVE, "+ Save current filter as a view…", bar)
    end
    {rows, selected || 1}
  end

  # The view a picker row index names, or nil for the `+ Save current filter…` and hide-static
  # rows.
  #
  # NOT a bare `views[i]?`: that row carries index `VIEW_ROW_SAVE` (-1), and Crystal's
  # `Array#[]?` WRAPS a negative index rather than answering nil — so `^E` on the save row would
  # have edited the LAST view in the list, overwriting the filter the operator had just typed
  # with an unrelated query. One helper, so no call site can forget the guard again.
  private def view_at(views : Array(SavedViews::View), i : Int32) : SavedViews::View?
    view_row_action?(i) ? nil : views[i]?
  end

  # `active` is nil for All, and All is a row like any other — so "nothing is narrowing" has to
  # mark the All row rather than none of them.
  private def active_view_matches?(view : SavedViews::View, active : SavedViews::View?) : Bool
    view.marked_active?(active)
  end

  # ↵ — make this the project's view, and persist it. The toast names the QUERY as well as the
  # name: a view is a standing filter the operator may not revisit for days, and the one moment
  # it can be explained for free is the moment it is switched on.
  # Answers whether the view is now active; a refused write has set the toast.
  private def activate_view(view : SavedViews::View?) : Bool
    return false unless view
    store = @session.store
    unless SavedViews.set_active(store, view)
      # The store refused the write (busy/locked/closing). Applying the view in memory anyway
      # would leave the list filtered by something the next restart forgets, with no way to tell
      # the two states apart — so refuse both halves and say so.
      @toast = "could not save the view — the project store is busy"
      return false
    end
    history_controller.view.set_view(view)
    history_controller.view.reload(store)
    @toast = view.narrowing? ? "view: #{view.name} — #{view.query}" : "view: #{view.name} — no narrowing"
    true
  end

  # ^E — load the view's query into the filter bar and open it for editing. This is the ONLY
  # place a view's query is REPLACED into the bar, and it is explicit on purpose: picking a view
  # (↵) is a mode that leaves what the operator typed alone, which is the whole point of #776.
  # Re-saving under the same name updates the view.
  private def edit_view_query(i : Int32, view : SavedViews::View?) : Nil
    # nil is the `+ Save current filter…` or the hide-static row (see `view_at`). SAY so, rather
    # than letting the card come down on a keystroke that did nothing — ^X on the same row
    # already answers, and a silent dismissal is indistinguishable from ^E having worked.
    unless view
      @toast = i == VIEW_ROW_STATIC ? "pick a view to edit — ↵ on this row toggles static assets" : "pick a view to edit — ↵ on this row saves the filter instead"
      return
    end
    unless view.narrowing?
      @toast = "#{view.name} has no query to edit"
      return
    end
    if view.builtin?
      # Loaded, not refused: a built-in is a fine STARTING POINT for a view of your own, and the
      # bar is where you would tailor it. Saving it lands in one of the two writable scopes, so
      # nothing here can modify the built-in itself.
      @toast = "#{view.name} is built in — edit and save it under a new name"
    end
    history_controller.set_history_query(view.query)
    history_controller.history_query
  end

  # ^X — delete a saved view, in place, the way every other LibraryPicker delete works. Built-ins
  # are refused by name rather than hidden: an operator who tries is asking a reasonable question
  # and deserves the answer.
  private def delete_view(lp : LibraryPicker, i : Int32, views : Array(SavedViews::View)) : Nil
    return @toast = "pick a view to delete" if view_row_action?(i)
    return unless view = views[i]?
    if view.builtin?
      @toast = "#{view.name} is a built-in view — it can't be deleted"
      return
    end
    store = @session.store
    # Deleting the ACTIVE view leaves a dangling pointer; drop back to All rather than keep
    # filtering by something no longer in the list. `SavedViews.delete` keeps the SAVED pointer
    # off it, the same call MCP and the CLI make. The saved pointer and this TUI's lens are
    # separate questions: a peer may have pointed the project at this view since.
    left = false
    case SavedViews.delete(store, view)
    in SavedViews::DeleteOutcome::NotDeleted
      return @toast = "could not delete #{view.name} — the store is busy"
    in SavedViews::DeleteOutcome::RemoveRefused
      # The pointer may already say All: re-read it, so this lens agrees with what was saved.
      history_controller.resolve_active_view
      history_controller.view.reload(store)
      return @toast = "could not delete #{view.name} — the store is busy; if it was the active view, that is All now"
    in SavedViews::DeleteOutcome::PointerLeft
      left = true
    in SavedViews::DeleteOutcome::Deleted
    end
    if (active = history_controller.view.active_view) && active.key == view.key
      history_controller.view.set_view(nil)
      history_controller.view.reload(store)
    end
    fresh = SavedViews.merged(store)
    bar = history_controller.view.query
    lp.set_rows(view_rows(fresh, history_controller.view.active_view, bar).first)
    @toast = if left
               "deleted view #{view.name}, but another gori made it the active view meanwhile and the " \
               "project store refused the reset — pick another view"
             else
               "deleted view #{view.name}"
             end
    # The card stays up and its rows were just replaced, so the closures the open-site installed
    # are now indexing a stale array. Reinstall them against the fresh one.
    install_view_hooks(lp, fresh, bar)
  end

  # `+ Save current filter…` — step one: the name. Seeded with the active view's name when one
  # is on, so "tweak the filter and re-save" is ↵↵ rather than retyping.
  private def open_view_save(query : String) : Nil
    if reason = SavedViews.unusable_query_reason(query)
      @toast = "can't save this filter: #{reason}"
      return
    end
    seed = history_controller.view.active_view.try { |v| v.builtin? ? "" : v.name } || ""
    np = NamePromptOverlay.new("SAVE VIEW", query, seed)
    np.on_commit = -> {
      name = np.name
      if reason = SavedViews.unusable_name_reason(name)
        @toast = reason
        false # keep the card up — the operator has a name to fix, not a decision to redo
      else
        open_view_scope(name, query)
        true
      end
    }
    open_overlay(np)
  end

  # Step two: which store. Asked rather than defaulted because the two answers mean different
  # things — a `src:` view belongs in every project, a `host:api.acme.test` one belongs in this
  # engagement — and that is a judgement only the operator can make. Same two-scope question
  # `gori run views add --scope` and MCP `create_view{scope}` ask.
  private def open_view_scope(name : String, query : String) : Nil
    cp = ChoicePicker.new("SAVE VIEW WHERE", [
      ChoicePicker::Choice.new("PROJECT — this engagement only", 'p', Theme.accent, 0),
      ChoicePicker::Choice.new("GLOBAL — every project", 'g', Theme.orange, 1),
    ], 0, :view_scope)
    # esc on the scope step goes back to the name, so a typed name is not lost to a keystroke
    # the operator meant as "wait, which scope?". The seam allows it: a modal opened from inside
    # another's commit is not closed afterwards (see `close_active_overlay`).
    open_choice_picker(cp) { |p| save_view(name, query, p.selected_value == 1 ? "global" : "project") }
  end

  # Create, update or MOVE, decided by where a view of this name already lives. One flow rather
  # than three verbs, because from the operator's side there is one intent — "this filter, under
  # this name, in this scope" — and the difference is a fact about the stores, not about what
  # they asked for. Each outcome names itself in the toast so the fact is never a surprise.
  private def save_view(name : String, query : String, scope : String) : Nil
    store = @session.store
    existing = SavedViews.save_target(store, name, scope)
    if existing && existing.scope == scope
      unless SavedViews.update(store, existing, name, query)
        return @toast = "could not update #{name} — the store is busy"
      end
      done = "updated view #{name} (#{scope})"
      activated_toast(activate_view(SavedViews::View.new(existing.id, name, query, scope)), done)
    elsif existing
      # The name exists in the OTHER scope. Re-home it and take the new query with it, rather
      # than leaving two views one `--view NAME` would silently have to choose between.
      # Name and query travel WITH the move (see `SavedViews.set_scope`), so there is no
      # follow-up edit whose refusal could leave the list filtered by a query that was never
      # persisted — and no window where the destination holds the OLD name.
      unless moved = SavedViews.set_scope(store, existing, scope, name, query)
        return @toast = "could not move #{name} to #{scope} — the store is busy"
      end
      # A refused activation here also leaves a pointer that named the view at its OLD id.
      activated_toast(activate_view(moved), "moved view #{name} to #{scope}")
    else
      unless created = SavedViews.add(store, name, query, scope)
        return @toast = "could not save #{name} — the store is busy"
      end
      activated_toast(activate_view(created), "saved view #{name} (#{scope})")
    end
  end

  # The save committed either way; a refused activation must not be toasted over as plain done.
  private def activated_toast(activated : Bool, done : String) : Nil
    @toast = activated ? done : "#{done}, but could not make it the active view — the project store is busy"
  end
end
