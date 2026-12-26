require "../tab_controller"
require "./sitemap_controller"
require "./discover_controller"
require "./diff_controller"
require "./params_controller"

module Gori::Tui
  # The Target parent tab: a fixed sub-tab multiplexer over the Sitemap, Discover, Diff and
  # Params views — "‹ Sitemap · Discover · Diff · Params ›". It composes the child controllers (they are NOT
  # registered in the Runner's @tabs) and forwards nearly every hook to the active child.
  # command_scope/command_section delegate to the child, so every existing Sitemap verb keeps
  # firing when the Sitemap sub-tab is active, Discover verbs when Discover is, and the retest
  # Diff verbs when Diff is — no re-scoping.
  #
  # Diff belongs HERE and not beside the Comparer for the same reason Sitemap does: it is a
  # question about the endpoint map ("what is on this target that was not there last time"),
  # and it keys its rows on the very tree the sub-tab next to it draws. Params (#1231) is the
  # same kind of question — "what inputs does this map take?" — over the same flow set.
  class TargetController < TabController
    SUBS = ["Sitemap", "Discover", "Diff", "Params"]

    def initialize(host : Host)
      super(host)
      @sitemap = SitemapController.new(host)
      @discover = DiscoverController.new(host)
      @diff = DiffController.new(host)
      @params = ParamsController.new(host, @sitemap.view)
      # Built ONCE: `active_child` is on the render path and every forwarded hook goes
      # through it, so materialising this list per call would allocate a few times per frame.
      @children = [@sitemap, @discover, @diff, @params] of TabController
      @active_sub = 0
    end

    # child accessors (the Runner reaches Sitemap/Discover verbs through these)
    def sitemap : SitemapController
      @sitemap
    end

    def discover : DiscoverController
      @discover
    end

    def diff : DiffController
      @diff
    end

    def params : ParamsController
      @params
    end

    def sitemap_active? : Bool
      @active_sub == 0
    end

    def discover_active? : Bool
      @active_sub == 1
    end

    # Indexed rather than a ternary chain: a third sub-tab is exactly where an
    # `@active_sub == 0 ? … : …` starts answering "Discover" for Diff.
    private def active_child : TabController
      @children[@active_sub]
    end

    # --- identity ---
    def tab : Symbol
      :target
    end

    def command_scope : Verb::Scope
      active_child.command_scope
    end

    def command_section : Symbol
      active_child.command_section
    end

    # The Display… rows' state (#1274) is the child's: the Sitemap's folds, the Params tab's
    # headers lens. Without this the Runner asked this shell, whose default says nothing.
    def menu_state(verb_id : String) : String?
      active_child.menu_state(verb_id)
    end

    # --- sub-tab strip (fixed set: no ^N/^W create/close) ---
    def subtab_labels : Array(String)?
      SUBS
    end

    def subtab_index : Int32
      @active_sub
    end

    def subtabs_fixed? : Bool
      true
    end

    def move_subtab(dir : Int32) : Nil
      set_sub(@active_sub + dir)
    end

    def jump_subtab(idx : Int32) : Nil
      set_sub(idx)
    end

    private def set_sub(idx : Int32) : Nil
      idx = idx.clamp(0, SUBS.size - 1)
      return if idx == @active_sub
      active_child.commit # flush any outgoing in-progress edit (base no-op for both children today)
      @active_sub = idx
      active_child.on_enter # refresh the incoming child (Sitemap re-derives its tree)
    end

    # --- rendering ---
    def render_body(screen : Screen, rect : Rect, focus : Symbol) : Nil
      # Sitemap is a single tree that relies on the outer frame gilding on focus; Discover
      # draws its own inner cards, so its outer frame stays a hairline (multi_pane).
      shell = BodyChrome.shell_focused(focus, multi_pane: @active_sub == 1)
      subtabs_focused = focus == :subtabs
      @subtab_start = BodyChrome.framed_body(screen, rect, shell, subtabs_focused,
        subtab_labels, @active_sub, @subtab_start,
        tab: tab, find: subtab_find_shown?, find_lit: @host.subtab_find_focused?, marked: marked_chip_set) do |content|
        case @active_sub
        when 0 then @sitemap.render_content(screen, content, focus)
        when 1 then @discover.render_content(screen, content, focus)
        when 2 then @diff.render_content(screen, content, focus)
        else        @params.render_content(screen, content, focus)
        end
      end
    end

    def handle_click(rect : Rect, mx : Int32, my : Int32) : Bool
      content = BodyChrome.content_rect(rect, tab: tab, strip: true)
      case @active_sub
      when 0 then @sitemap.handle_click_content(content, mx, my)
      when 1 then @discover.handle_click_content(content, mx, my)
      when 2 then @diff.handle_click_content(content, mx, my)
      else        @params.handle_click_content(content, mx, my)
      end
    end

    # Same rect derivation as `handle_click`, so a pair of clicks hit-tests once. Each sub-tab
    # answers for its own rows: the Sitemap folds/unfolds a folder or opens a leaf, Discover
    # opens a finding's flow, Diff sends a row's pair to the Comparer.
    def handle_double_click(rect : Rect, mx : Int32, my : Int32) : Bool
      content = BodyChrome.content_rect(rect, tab: tab, strip: true)
      case @active_sub
      when 0 then @sitemap.handle_double_click_content(content, mx, my)
      when 1 then @discover.handle_double_click_content(content, mx, my)
      when 2 then @diff.handle_double_click_content(content, mx, my)
      else        @params.handle_double_click_content(content, mx, my)
      end
    end

    # `y` — the cursor row (or the marks) of whichever sub-tab is up, as text.
    def copy_row : Nil
      case @active_sub
      when 0 then @sitemap.copy_row
      when 1 then @discover.copy_row
      when 2 then @diff.copy_row
      else        @params.copy_row
      end
    end

    # --- forwarded input / focus / lifecycle ---
    # Target is a shell over Sitemap / Discover / Diff / Params — each answers for its own panes.
    def body_takes_text? : Bool
      active_child.body_takes_text?
    end

    def handle_body_key(ev : Termisu::Event::Key) : Bool
      active_child.handle_body_key(ev)
    end

    # The Params list's `/` bar, through the Runner's generic `RowFilter` arm.
    def list_filter_editing? : Bool
      active_child.list_filter_editing?
    end

    def handle_list_filter_key(ev : Termisu::Event::Key) : Bool
      active_child.handle_list_filter_key(ev)
    end

    def handle_wheel(step : Int32) : Bool
      active_child.handle_wheel(step)
    end

    # Discover hit-tests its cards, so it gets the content rect `handle_click` hands it (the
    # raw rect put the panes two rows off: a notch over the strip changed the selected run).
    def handle_wheel_at(step : Int32, mx : Int32, my : Int32, rect : Rect) : Bool
      return active_child.handle_wheel_at(step, mx, my, rect) unless @active_sub == 1
      @discover.handle_wheel_at_content(step, mx, my, BodyChrome.content_rect(rect, tab: tab, strip: true))
    end

    def body_scroll(delta : Int32) : Bool
      active_child.body_scroll(delta)
    end

    def page_rows : Int32?
      active_child.page_rows
    end

    def set_preedit(text : String) : Bool
      active_child.set_preedit(text)
    end

    def body_badge : Symbol
      active_child.body_badge
    end

    # --- the MCP selection snapshot (#1091), forwarded like every other hook ---
    # Sitemap is a CHILD here and is not registered in the Runner's @tabs, so without these
    # three the shell would ask this parent (whose defaults say "nothing") and a marked
    # sitemap would never reach an agent at all.

    def selection_kind : String?
      active_child.selection_kind
    end

    def write_selection_fields(j : JSON::Builder) : Nil
      active_child.write_selection_fields(j)
    end

    def list_selection_ident : SelectionIdent
      active_child.list_selection_ident
    end

    # The two hooks that are NOT the active child's answer: marks on the Sitemap survive while
    # the operator reads Discover beside it, and the roll-up exists to say so. The KIND has to
    # come from the child holding them for the same reason — labelling four sitemap nodes with
    # whatever Discover would have called its own selection is worse than saying nothing.
    def mcp_mark_count : Int32
      @children.sum(&.mcp_mark_count)
    end

    def mcp_marked_count : Int32
      @children.sum(&.mcp_marked_count)
    end

    def mcp_mark_kind : String?
      @children.find { |c| c.mcp_marked_count > 0 }.try(&.mcp_mark_kind)
    end

    def shortcut_hints(menu : HintRow::Menu? = nil) : HintRow
      active_child.shortcut_hints(menu)
    end

    def goto_symbol : Symbol?
      active_child.goto_symbol
    end

    def pane_advance(dir : Int32) : Bool
      active_child.pane_advance(dir)
    end

    def focus_first : Nil
      active_child.focus_first
    end

    def focus_last : Nil
      active_child.focus_last
    end

    def focus_resume : Nil
      active_child.focus_resume
    end

    def on_enter : Nil
      active_child.on_enter
    end

    def on_external_change : Nil
      active_child.on_external_change
    end

    def commit : Bool
      active_child.commit
    end

    # A finished Discover job's notification jumps here: select the Discover sub-tab and
    # reveal the run.
    def reveal_session(id : Int64, activate : Proc(Nil)) : Bool
      @discover.reveal_session(id, -> {
        activate.call
        set_sub(1)
      })
    end

    def select_discover : Nil
      set_sub(1)
    end

    def diff_active? : Bool
      @active_sub == 2
    end

    def params_active? : Bool
      @active_sub == 3
    end

    # The Sitemap's `p`: switch to Params narrowed to the row the operator was on.
    # The rescan starts FIRST, so the sub-tab's `on_enter` finds one in flight and does not
    # start a second, unnarrowed one.
    def select_params(target : ParamsView::Target?) : Nil
      @params.set_target(target)
      set_sub(3)
    end
  end
end
