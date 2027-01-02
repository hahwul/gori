require "../tab_controller"
require "../dom_view"
require "../../markdown"

module Gori::Tui
  # The DOM tab: what hooked pages wrote to dangerous sinks (Events) and the `message`
  # listeners they registered (Listeners). Two fixed sub-tabs over one table, each a list above
  # the detail of its selected row. The hooks are the session's (`Session#dom`); this tab is
  # where the operator turns them on.
  class DomController < TabController
    SUBS = ["Events", "Listeners"]

    def initialize(host : Host)
      super(host)
      registry = host.session.registry
      @views = [DomView.new(Dom::Kind::Sink, registry), DomView.new(Dom::Kind::Listener, registry)]
      @sub = 0
      @subtab_start = 0
    end

    def view : DomView
      @views[@sub]
    end

    def tab : Symbol
      :dom
    end

    def command_scope : Verb::Scope
      Verb::Scope::Dom
    end

    def command_section : Symbol
      view.detail_focused? ? :detail : :common
    end

    # --- sub-tab strip (fixed 2: no create/close) ---

    def subtab_labels : Array(String)?
      SUBS
    end

    def subtab_index : Int32
      @sub
    end

    def subtabs_fixed? : Bool
      true
    end

    def move_subtab(dir : Int32) : Nil
      jump_subtab(@sub + dir)
    end

    def jump_subtab(idx : Int32) : Nil
      idx = idx.clamp(0, SUBS.size - 1)
      return if idx == @sub
      view.filter.keep
      @sub = idx
      reading { |store| view.refresh(store) }
    end

    # --- rendering ---

    # Cards on the canvas, no outer frame (`BodyChrome.framed`).
    def body_shell? : Bool
      false
    end

    def render_body(screen : Screen, rect : Rect, focus : Symbol) : Nil
      @subtab_start = BodyChrome.framed_body(screen, rect, false, focus == :subtabs,
        subtab_labels, @sub, @subtab_start,
        tab: tab, find: subtab_find_shown?, find_lit: @host.subtab_find_focused?, marked: marked_chip_set, shell: body_shell?) do |content|
        view.render(screen, content, focus == :body, hooks.on?, scoped?)
      end
      render_state(screen, rect)
    end

    # The hooks' state at the right end of the strip, dropped where the chips leave no room.
    private def render_state(screen : Screen, rect : Rect) : Nil
      sidebar = SubtabSidebar.layout(tab, rect)
      strip = if sidebar
                Rect.new(sidebar.content.x, rect.y, sidebar.content.w, 1)
              else
                BodyChrome.strip_rect(rect, strip: true, shell: body_shell?) || return
              end
      text = state_label
      x = strip.right - 1 - Screen.draw_width(text)
      return if x < strip.x + (sidebar ? 0 : SUBS.sum(&.size) + 16)
      screen.text(x, strip.y, text, hooks.active? ? Theme.orange : Theme.muted, Theme.bg)
    end

    private def state_label : String
      return "HOOKS OFF" unless hooks.on?
      count = @host.session.scope.include_count
      count > 0 ? "HOOKS ON · #{Gori.plural(count, "include rule")}" : "HOOKS ON · no include rule"
    end

    private def hooks : Dom::Hooks
      @host.session.dom
    end

    private def scoped? : Bool
      @host.session.scope.include_count > 0
    end

    private def content(rect : Rect) : Rect
      BodyChrome.content_rect(rect, tab: tab, strip: true, shell: body_shell?)
    end

    def body_badge : Symbol
      return :editor if list_filter_editing?
      view.detail_focused? ? :detail : :body
    end

    def body_takes_text? : Bool
      list_filter_editing?
    end

    def shortcut_hints(menu : HintRow::Menu? = nil) : HintRow
      return HintRow.input("Keep", "Clear") if list_filter_editing?
      row = HintRow.new(@host.session.registry, menu: menu)
      if view.detail_focused?
        row.arrows("Move")
        row.verb("dom.copy", "Copy")
        flow_hints(row)
        row.menu_exit("Back")
        return row
      end
      if view.selected
        row.arrows("Select")
        row.enter("Detail")
        flow_hints(row)
        row.verb("dom.copy", "Copy", :secondary)
        row.verb("dom.issue", "Add issue", :secondary)
      end
      row.verb("dom.hooks", hooks.on? ? "Hooks off" : "Hooks on")
      row.verb("dom.filter", "Filter", :secondary)
      row.verb("dom.clear", "Clear", :secondary) if view.selected
      row.menu_exit("Strip")
      row
    end

    private def flow_hints(row : HintRow) : Nil
      page, script = view.flows
      row.verb("dom.open-page", "Page flow") if page
      row.verb("dom.open-script", "Script flow", :secondary) if script
    end

    def menu_state(verb_id : String) : String?
      case verb_id
      when "dom.show-all" then SpaceMenu.on_off(view.unmatched?)
      end
    end

    # --- keys ---

    def handle_body_key(ev : Termisu::Event::Key) : Bool
      return false if ev.ctrl? || ev.alt?
      view.detail_focused? ? detail_key(ev) : list_key(ev)
    end

    private def list_key(ev : Termisu::Event::Key) : Bool
      case
      when ev.key.escape? then @host.request_focus(:subtabs)
      when nav_up?(ev)
        view.at_top? ? @host.request_focus(:subtabs) : move(-1)
      when nav_down?(ev) then move(1)
      when ev.key.enter? then view.focus_pane(:detail)
      else                    return false
      end
      true
    end

    private def detail_key(ev : Termisu::Event::Key) : Bool
      pane = view.detail
      case
      when ev.key.escape? then view.focus_pane(:list)
      when nav_up?(ev)
        pane.at_top? && !ev.shift? ? view.focus_pane(:list) : pane.move(-1, 0, selecting: ev.shift?)
      when nav_down?(ev) then pane.move(1, 0, selecting: ev.shift?)
      when ev.key.left?  then pane.move(0, -1, selecting: ev.shift?)
      when ev.key.right? then pane.move(0, 1, selecting: ev.shift?)
      else                    return pane.motion_key(ev)
      end
      true
    end

    private def move(delta : Int32) : Nil
      view.move(delta)
      view.sync_detail(@host.session.store)
    end

    def pane_advance(dir : Int32) : Bool
      return false if (dir > 0) == view.detail_focused?
      view.focus_pane(dir > 0 ? :detail : :list)
    end

    def focus_first : Nil
      view.focus_pane(:list)
    end

    def focus_last : Nil
      view.focus_pane(:detail)
    end

    def body_scroll(delta : Int32) : Bool
      view.detail_focused? ? view.detail.scroll_view(delta) : move(delta)
      true
    end

    def page_rows : Int32?
      view.page_rows
    end

    # --- filter ---

    def list_filter_editing? : Bool
      view.filter.editing?
    end

    def handle_list_filter_key(ev : Termisu::Event::Key) : Bool
      view.filter.handle_key(ev)
      view.refilter
      view.sync_detail(@host.session.store)
      true
    end

    def set_preedit(text : String) : Bool
      view.filter.set_preedit(text)
    end

    def dom_filter : Nil
      @host.focus_body
      view.focus_pane(:list)
      view.filter.start
    end

    # --- mouse ---

    def handle_click(rect : Rect, mx : Int32, my : Int32) : Bool
      @host.focus_body
      list, detail = view.cards(content(rect))
      if detail && detail.contains?(mx, my)
        view.filter.keep
        view.focus_pane(:detail)
        view.detail.click(view.detail_rect(detail), mx, my)
      elsif list && list.contains?(mx, my)
        view.focus_pane(:list)
        if my == list.y
          dom_filter
        elsif index = view.row_at(list, mx, my)
          view.filter.keep
          view.select(index)
          view.sync_detail(@host.session.store)
        end
      end
      true
    end

    def handle_double_click(rect : Rect, mx : Int32, my : Int32) : Bool
      list, detail = view.cards(content(rect))
      return view.detail.select_word(view.detail_rect(detail), mx, my) if detail && detail.contains?(mx, my)
      return false unless list && (index = view.row_at(list, mx, my))
      @host.focus_body
      view.select(index)
      view.sync_detail(@host.session.store)
      view.focus_pane(:detail)
    end

    def supports_drag? : Bool
      view.detail_focused?
    end

    def handle_drag(rect : Rect, mx : Int32, my : Int32) : Nil
      detail = view.cards(content(rect))[1] || return
      view.detail.click(view.detail_rect(detail), mx, my, selecting: true) if view.detail_focused?
    end

    def handle_wheel_at(step : Int32, mx : Int32, my : Int32, rect : Rect) : Bool
      detail = view.cards(content(rect))[1]
      detail && detail.contains?(mx, my) ? view.detail.scroll_view(step) : move(step)
      true
    end

    # --- actions ---

    def dom_hooks : Nil
      if hooks.on?
        hooks.disable
        @host.status("DOM hooks off. Reload a page to drop gori's script")
      elsif hooks.enable
        @host.status("DOM hooks on for pages in scope. Reload a page to hook it")
      else
        @host.status("add a scope include rule in Project first: hooks change pages in scope only")
      end
    end

    def dom_show_all : Nil
      view.toggle_unmatched
      reload
      @host.status(view.unmatched? ? "DOM: every write" : "DOM: only writes whose value came from outside the page")
    end

    def dom_copy : Nil
      text, what = view.copy_text
      copy_text(text, what)
    end

    def dom_delete : Nil
      e = view.selected || return
      return @host.status("NOT deleted (project busy), the event is still there") unless @host.session.store.delete_dom_event(e.id)
      reload
      @host.status("deleted 1 DOM event")
    end

    def events_sub? : Bool
      @sub == 0
    end

    record IssueDraft, title : String, host : String, flow : Int64?, notes : String

    def issue_draft : IssueDraft?
      e = view.selected || return nil
      title = e.kind.sink? ? "DOM: #{e.source.presence || "a value"} reaches #{e.name} on #{e.path}" : "DOM: message listener on #{e.path} (origin check: #{e.name})"
      page, script = view.flows
      IssueDraft.new(title, e.host, page || script, issue_notes(e))
    end

    private def issue_notes(e : Store::DomEvent) : String
      String.build do |io|
        io << "Reported by gori's DOM hooks. Confirm it in a browser.\n\n"
        io << "page:   " << Markdown.exact(e.page_url) << '\n'
        io << "script: " << (e.location.presence.try { |s| Markdown.exact(s) } || "not named") << '\n'
        io << "from:   " << (e.source.presence.try { |s| Markdown.exact(s) } || "nothing the page received") << '\n' if e.kind.sink?
        io << "\n--- " << (e.kind.sink? ? "value" : "handler") << " ---\n" << Markdown.block(e.value)
        io << "\n--- last message, from " << Markdown.exact(e.origin) << " ---\n" << Markdown.block(e.message) unless e.message.empty?
        io << "\n--- stack ---\n" << Markdown.block(e.frames.join('\n') { |f| "#{f.function.presence || "(anonymous)"}  #{f.url}:#{f.line}:#{f.column}" })
      end
    end

    # --- READ-pane delegators ---

    def dom_detail_readable? : Bool
      view.detail_focused?
    end

    def selection_active? : Bool
      view.detail_focused? && view.detail.selection?
    end

    def selection_text : String
      view.detail_focused? ? view.detail.copy_text : ""
    end

    def select_line : Nil
      view.detail.select_line if view.detail_focused?
    end

    def clear_selection : Nil
      view.detail.clear_selection
    end

    # --- lifecycle ---

    def on_enter : Nil
      reading { |store| view.refresh(store) }
    end

    def on_external_change : Nil
      reading { |store| view.refresh(store) }
    end

    def reload : Nil
      reading { |store| view.reload(store) }
    end

    private def reading(& : Store ->) : Nil
      yield @host.session.store
    rescue ex : DB::Error | SQLite3::Exception
      Log.warn(exception: ex) { "dom: reading the events failed" }
      @host.status("could not read the DOM events, see gori.log")
    end
  end
end
