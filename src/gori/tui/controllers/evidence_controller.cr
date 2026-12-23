require "../tab_controller"
require "../evidence_view"
require "../../hotkeys"

module Gori::Tui
  # The Evidence tab: a project-wide, read-only metadata list whose row opens the existing
  # frozen request/response viewer. Link/delete/duplicate/compare remain Runner-mediated
  # because they cross tabs or open overlays; this controller owns only list navigation.
  class EvidenceController < TabController
    def initialize(host : Host)
      super(host)
      @evidence = EvidenceView.new(@host.session.registry)
    end

    def view : EvidenceView
      @evidence
    end

    def tab : Symbol
      :evidence
    end

    def command_scope : Verb::Scope
      Verb::Scope::Evidence
    end

    def render_body(screen : Screen, rect : Rect, focus : Symbol) : Nil
      focused = focus == :body
      BodyChrome.framed(screen, rect, focused) { |inner| @evidence.render(screen, inner, focused) }
    end

    def handle_body_key(ev : Termisu::Event::Key) : Bool
      return handle_query_key(ev) if @evidence.querying?
      return false if ev.ctrl? || ev.alt?
      case
      when nav_up?(ev)
        @evidence.at_top? ? @host.request_focus(:menu) : @evidence.move(-1)
        true
      when nav_down?(ev)
        @evidence.move(1)
        true
      when ev.key.escape?
        if @evidence.compare_anchor
          @evidence.clear_compare
          @host.status("evidence comparison cancelled")
        else
          @host.request_focus(:menu)
        end
        true
      else
        false
      end
    end

    def body_scroll(delta : Int32) : Bool
      @evidence.move(delta)
      true
    end

    def page_rows : Int32?
      @evidence.list_page_rows
    end

    def body_badge : Symbol
      @evidence.querying? ? :editor : :body
    end

    # The `/` filter is text, so the digit family stands down inside it — `evidence:26`
    # or a date filter must land in the bar rather than jumping four tabs. Same rule and
    # same reason as History's and Issues' query bars (TabController#body_takes_text?).
    def body_takes_text? : Bool
      @evidence.querying?
    end

    def shortcut_hints(menu : HintRow::Menu? = nil) : HintRow
      return HintRow.input("Apply", "Clear") if @evidence.querying?
      row = HintRow.new(@host.session.registry, menu: menu)
      if anchor = @evidence.compare_anchor
        row.note("A=##{anchor}", :context)
        row.arrows("Move to B", :primary)
        row.verb("evidence.compare", ConsoleGlyphs.ascii? ? "Compare (older->newer)" : "Compare (older→newer)")
        row.escape("Cancel")
      else
        if @evidence.selected
          row.arrows("Move")
          row.verb("evidence.open", "Open")
          row.verb("evidence.copy", "Copy", :secondary)
          row.verb("evidence.compare", "Compare", :secondary)
          row.verb("evidence.issue", "Issue", :extra)
          row.verb("evidence.source", "Source", :extra)
        end
        row.verb("evidence.filter", "Filter")
        row.menu_exit("Tabs")
      end
      row
    end

    def handle_click(rect : Rect, mx : Int32, my : Int32) : Bool
      @host.focus_body
      if idx = @evidence.row_at(rect.inset(1, 1), mx, my)
        @evidence.select(idx)
      end
      true
    end

    def handle_double_click(rect : Rect, mx : Int32, my : Int32) : Bool
      return false unless idx = @evidence.row_at(rect.inset(1, 1), mx, my)
      @evidence.select(idx)
      @host.evidence_open
      true
    end

    def handle_query_key(ev : Termisu::Event::Key) : Bool
      key = ev.key
      if action = LineEdit.action(ev)
        @evidence.query_edit(action)
      elsif key.enter?
        @evidence.stop_query
      elsif key.escape?
        @evidence.cancel_query
      elsif key.up?
        @evidence.recall_query
      elsif key.left?
        @evidence.query_move(-1)
      elsif key.right?
        @evidence.query_move(1)
      elsif key.backspace?
        @evidence.query_backspace
      elsif ch = LineEdit.typed_char(ev)
        @evidence.query_insert(ch)
        @evidence.set_preedit("")
      end
      true
    end

    def set_preedit(text : String) : Bool
      return false unless @evidence.querying?
      @evidence.set_preedit(text)
      true
    end

    def on_enter : Nil
      @evidence.reload(@host.session.store)
    end

    def on_external_change : Nil
      @evidence.reload(@host.session.store)
    end
  end
end
