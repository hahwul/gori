require "../tab_controller"
require "../activity_view"

module Gori::Tui
  class ActivityController < TabController
    getter view : ActivityView
    @feed : ActivityView
    property back_to_notifications : Proc(Nil)?

    def initialize(host : Host)
      super(host)
      @feed = @view = ActivityView.new(host.session.registry)
      @view.on_activity_scroll = -> { page_activity }
    end

    def tab : Symbol
      :activity
    end

    def command_scope : Verb::Scope
      Verb::Scope::ProjectActivity
    end

    def render_body(screen : Screen, rect : Rect, focus : Symbol) : Nil
      @view.render(screen, rect, focused: focus == :body)
    end

    def body_badge : Symbol
      activity_querying? ? :editor : :body
    end

    def body_takes_text? : Bool
      activity_querying?
    end

    def set_preedit(text : String) : Bool
      return false unless activity_querying?
      @view.activity_filter_field.set_preedit(text)
      true
    end

    def show_event(row : Store::EventRow) : Nil
      # Keep the regular feed's filters intact, even when they hide this event.
      @view = ActivityView.new(@host.session.registry, linked_event: row)
    end

    private def linked_event? : Bool
      !@view.linked_event.nil?
    end

    # Re-entering a tab or leaving an exact link is a head refresh. Only an
    # explicit refresh or a filter edit should restart the walk at page one.
    def on_enter : Nil
      resume_feed
    end

    private def resume_feed : Nil
      select_feed
      on_external_change
    end

    private def select_feed : Nil
      @back_to_notifications = nil
      @view = @feed
    end

    def handle_click(rect : Rect, mx : Int32, my : Int32) : Bool
      @host.focus_body
      if row = @view.activity_gauge_row(rect, mx, my) || @view.activity_row_at(rect, mx, my)
        @view.activity_select_at(row)
        page_activity
      end
      true
    end

    def handle_wheel_at(step : Int32, mx : Int32, my : Int32, rect : Rect) : Bool
      body_scroll(step) if rect.contains?(mx, my)
      true
    end

    def handle_double_click(rect : Rect, mx : Int32, my : Int32) : Bool
      return false unless idx = @view.activity_row_at(rect, mx, my)
      @view.activity_select_at(idx)
      @host.activity_open
      true
    end

    def shortcut_hints(menu : HintRow::Menu? = nil) : HintRow
      return HintRow.input("Keep", "Clear") if activity_querying?
      view = @view
      row = HintRow.new(@host.session.registry, menu: menu)
      if event = view.activity_selected_row
        row.arrows("Select", :primary) if view.activity_rows.size > 1 || view.activity_more?
        row.verb("activity.open", "Open") if ActivityView.activity_target(event)
        row.verb("activity.detail", "Detail", :primary)
        row.verb("activity.copy", "Copy", :secondary)
      end
      if linked_event?
        row.add("Esc", @back_to_notifications ? "Notifications" : "Back to feed", :exit)
        return row
      end
      row.verb("activity.find", "Filter")
      row.verb("activity.clear-filters", "Reset filters", :secondary) if view.activity_filtered?
      row.verb("activity.filter-source", "Source", :extra)
      row.verb("activity.filter-level", "Level", :extra)
      row.verb("activity.filter-actor", "Actor", :extra)
      row.verb("activity.clear", "Clear all", :secondary) unless view.activity_rows.empty?
      row.add("Space", "Menu", :essential)
      # Esc clears a committed text query first. The filter chips survive it.
      row.add("Esc", view.activity_filter_field.value.empty? ? "Tabs" : "Clear query", :exit)
      row
    end

    # A toast is transient. Keep a read failure visible until a successful read.
    def reload_activity : Nil
      select_feed
      @view.reload_activity(@host.session.store)
    rescue ex : DB::Error | SQLite3::Exception
      @view.read_failure = ActivityView::ReadFailure::Reload
      Log.warn(exception: ex) { "activity: event feed read failed" }
      @host.status("could not read the event feed — see gori.log")
    end

    # As `reload_activity`, but keeps the pages already loaded. Same rescue, same reason: the
    # rows ARE the answer, so a swallowed read error must not render as a quiet feed.
    def on_external_change : Nil
      if row = @view.linked_event
        if @host.session.store.event_row(row.id)
          @view.read_failure = nil
          return
        end
        select_feed
        @host.status("Activity event no longer available")
      end
      return reload_activity if @view.read_failure.try(&.reload?)
      @view.refresh_activity(@host.session.store, @host.list_cursor_held?)
    rescue ex : DB::Error | SQLite3::Exception
      @view.read_failure ||= ActivityView::ReadFailure::Refresh
      Log.warn(exception: ex) { "activity: event feed refresh failed" }
      @host.status("could not read the event feed — see gori.log")
    end

    def handle_body_key(ev : Termisu::Event::Key) : Bool
      key = ev.key
      if ev.ctrl? && key.lower_p?
        @host.open_palette
      elsif key.escape?
        # esc peels one layer at a time: an open filter first (clearing it), then the tab.
        #
        # Releasing a filter MUST re-query. `activity_filter_cancel` clears the query and the
        # cursor but leaves the narrowed `@act_rows` — and the paging cursor that goes with
        # them — so without this the pane shows a subset as if it were the whole feed, under a
        # filter bar that says nothing is on, and paging from that cursor drops the events in
        # between.
        if linked_event?
          back = @back_to_notifications
          resume_feed
          back.try(&.call)
        elsif @view.activity_filter_cancel
          reload_activity
        else
          @host.request_focus(:menu)
        end
      elsif nav_up?(ev)
        if linked_event?
          resume_feed
        elsif @view.activity_at_top?
          @host.request_focus(:menu)
        else
          @view.activity_select(-1)
        end
      elsif nav_down?(ev)
        @view.activity_select(1)
        page_activity
      else
        # ↵ included: it is the second chord on `activity.open` (the shape `discover.open-flow`
        # already uses), so it reaches the verb through the keymap and stays rebindable rather
        # than being a hard-coded twin the Hotkeys editor cannot see.
        return false # ↵/o, s, l, a, /, r, ⇧X (activity.* verbs), space (menu), Global chords
      end
      true
    end

    # The filter bar owns keys while it is editing; claimed by the shell before the keymap so a
    # typed "s" filters instead of cycling the source chip. ↵ keeps the query and leaves edit
    # mode, esc clears it — the OAST callback-filter contract, so `/` means one thing app-wide.
    def activity_querying? : Bool
      @view.activity_querying?
    end

    def handle_activity_query_key(ev : Termisu::Event::Key) : Bool
      if ev.key.enter?
        @view.activity_filter_commit
        reload_activity
      elsif ev.key.escape?
        @view.activity_filter_cancel
        reload_activity
      else
        return false unless @view.activity_filter_field.handle_edit_key(ev)
        # Re-query per keystroke, like History's QL bar: the narrowing is the whole point of
        # typing, and a bar that only answered on ↵ would hide what the operator is aiming at.
        reload_activity
      end
      true
    end

    # Pull the next page once the cursor reaches the end of what is loaded. A short page does
    # NOT mean the feed ended — `events_recent` bounds each call to a scan window, so
    # `next_before` is the only thing that may be read as "that is all of it".
    private def page_activity : Nil
      return unless @view.activity_at_end? && @view.activity_more?
      return reload_activity if @view.read_failure.try(&.reload?)
      @view.activity_load_more(@host.session.store)
    rescue ex : DB::Error | SQLite3::Exception
      @view.read_failure = ActivityView::ReadFailure::Older
      Log.warn(exception: ex) { "activity: paging the event feed failed" }
      @host.status("could not read more of the event feed — see gori.log")
    end

    # --- ACTIVITY verbs (`s` `l` `a` `/` `r` `⇧X` via the keymap + the pane's action menu) ---
    def activity_filter_source : Nil
      @feed.activity_cycle_source
      reload_activity
      return if @view.read_failed?
      src = @view.activity_source
      @host.status(src ? "activity: source #{src}" : "activity: all sources")
    end

    def activity_filter_level : Nil
      @feed.activity_cycle_level
      reload_activity
      return if @view.read_failed?
      lvl = @view.activity_level
      @host.status(lvl ? "activity: level #{lvl}" : "activity: all levels")
    end

    def activity_filter_actor : Nil
      @feed.activity_cycle_actor
      reload_activity
      return if @view.read_failed?
      act = @view.activity_actor
      @host.status(act ? "activity: actor #{ActivityView.act_actor_label(act)}" : "activity: all actors")
    end

    def activity_clear_filters : Nil
      reload_activity if linked_event?
      unless @feed.activity_clear_filters
        @host.status("activity: no filters set")
        return
      end
      reload_activity
      return if @view.read_failed?
      @host.status("activity: filters cleared")
    end

    def activity_find : Nil
      resume_feed if linked_event?
      @host.focus_body
      @view.activity_filter_start
    end

    def activity_refresh : Nil
      reload_activity
    end

    def body_scroll(delta : Int32) : Bool
      @view.activity_select(delta)
      page_activity
      true
    end
  end
end
