require "../tab_controller"
require "../help_view"
require "../help_popup_overlay"

module Gori::Tui
  # The Help tab: three read-only sub-tabs sharing one strip — Shortcuts (the scrollable
  # cheat-sheet), Query (the QL reference) and About (brand art, version, author, GitHub).
  # Unlike Repeater/Notes the set is FIXED: no create/close/rename. The strip, focus
  # routing, ←/→, ^1-9 and click hit-testing all come free from the runner's shared
  # sub-tab machinery once we expose subtab_labels; we add only the page renderers.
  class HelpController < TabController
    # The fixed sub-tab strip. Index 0 (Shortcuts) is the default landing page,
    # preserving the tab's original behaviour. Query sits BESIDE Shortcuts rather than after
    # About: the two are the same kind of thing (a reference you scroll), where About is the
    # colophon, and ^2 landing on a reference reads better than ^2 landing on brand art.
    PAGE_LABELS = ["Shortcuts", "Query", "About"]

    @current : Int32 = 0

    # Derived from the LABEL rather than the index, so reordering `PAGE_LABELS` can never leave a
    # predicate pointing at a different page. Inserting Query already shifted About from 1 to 2 and
    # four separate `@current == 0` / `== 1` literals had to move with it — the failure mode being
    # a page that renders the wrong content or silently stops scrolling. The label is the thing
    # that actually names the page, and nothing in the strip machinery depends on a fixed position.
    # (Named predicates mirror `ProbeController#rules_tab?`; deriving them from the label goes one
    # step further.)
    private def page : String
      PAGE_LABELS[@current]? || PAGE_LABELS.first
    end

    private def query_page? : Bool
      page == "Query"
    end

    private def about_page? : Bool
      page == "About"
    end

    # About is a centred static block with nothing below the fold; the other two scroll.
    private def scrollable_page? : Bool
      !about_page?
    end

    # Scroll whichever page is showing. Each keeps its OWN offset (see `HelpView`), so switching
    # pages does not carry one page's position onto another.
    private def page_move(delta : Int32) : Nil
      return unless scrollable_page?
      query_page? ? @help.query_move(delta) : @help.move(delta)
    end

    private def page_at_top? : Bool
      query_page? ? @help.query_at_top? : @help.at_top?
    end

    def initialize(host : Host)
      super(host)
      @help = HelpView.new(host.session.registry)
    end

    def shortcuts_popup(tab : Symbol) : HelpPopupOverlay
      HelpPopupOverlay.shortcuts(@help, tab)
    end

    # Rebuild the cheat-sheet after settings:hotkeys save so labels match dispatch.
    def reload_help(registry : Verb::Registry) : Nil
      @help.reload(registry)
    end

    def tab : Symbol
      :help
    end

    def command_scope : Verb::Scope
      Verb::Scope::Help
    end

    # Search is a single-line editor: bracketed paste must type into it rather than being
    # refused as a command-bearing paste by the shell's safety gate.
    def body_badge : Symbol
      @help.searching? ? :editor : :body
    end

    # …and for the same reason the badge says `editor`, the digit family stands down while
    # it is open: `/` then `^1` or `base64` is a search for a key, not a tab jump.
    def body_takes_text? : Bool
      @help.searching?
    end

    # PageUp/PageDown/Home/End over the (long) Help cheat-sheet. move() clamps the top;
    # the bottom is clamped at render (clamp_scroll), so the large Home/End magnitude is
    # safe and lands on the last page.
    def body_scroll(delta : Int32) : Bool
      page_move(delta)
      true
    end

    # --- fixed sub-tab strip (no new/close/rename) ---
    def subtab_labels : Array(String)
      PAGE_LABELS
    end

    def subtab_index : Int32
      @current
    end

    # Both cancel an active body search only when the page ACTUALLY changes. The strip's
    # `step_left_or_find` calls `move_subtab(-1)` as a probe — "am I on the first chip?" is
    # answered by whether the index moved — so an unconditional cancel here would discard a
    # typed query on a no-op ← at chip 0.
    def move_subtab(dir : Int32) : Nil
      switch_page((@current + dir).clamp(0, PAGE_LABELS.size - 1))
    end

    def jump_subtab(idx : Int32) : Nil
      switch_page(idx) if 0 <= idx < PAGE_LABELS.size
    end

    private def switch_page(idx : Int32) : Nil
      return if idx == @current
      @help.cancel_search
      @current = idx
    end

    def subtabs_fixed? : Bool # constant set, read-only body — no ^N/^W, no editing
      true
    end

    def render_body(screen : Screen, rect : Rect, focus : Symbol) : Nil
      focused = focus == :body
      shell = BodyChrome.shell_focused(focus, multi_pane: false)
      @subtab_start = BodyChrome.framed_body(screen, rect, shell, focus == :subtabs, PAGE_LABELS, @current, @subtab_start,
        tab: tab, find: subtab_find_shown?, find_lit: @host.subtab_find_focused?, marked: marked_chip_set) do |content|
        if about_page?
          @help.render_about(screen, content)
        elsif query_page?
          @help.render_query(screen, content, focused: focused)
        else
          @help.render(screen, content, focused: focused) # Shortcuts
        end
      end
    end

    # Read-only navigation. ←/→ switch pages (claimed so arrows never fall through
    # to top-level tab switching — there's no caret to move here). ↑/↓ scroll whichever
    # page is showing; ↑ at its top (or on About, which does not scroll) steps up to the
    # strip. esc pops to the tab bar. EVERY other key falls through (return false)
    # so the space menu and the global keymap still see it.
    def handle_body_key(ev : Termisu::Event::Key) : Bool
      search_page = scrollable_page? ? (query_page? ? :query : :shortcuts) : nil
      return true if @help.handle_search_key(ev, search_page)
      case nav_key(ev)
      when :escape then @host.request_focus(:menu)
      when :left   then move_subtab(-1)
      when :right  then move_subtab(1)
      when :up     then (scrollable_page? && !page_at_top?) ? page_move(-1) : @host.request_focus(:subtabs)
      when :down   then page_move(1)
      else
        return false # ^P / space / q / global keys pass through
      end
      true
    end

    # The body's navigation vocabulary, arrows and vi letters collapsed onto one name.
    #
    # The letters are BARE-key navigation, which is what the ctrl/alt gate is for: termisu
    # decodes ^K/^L as LowerK/LowerL with the ctrl modifier set (unlike ^H/^I/^J, which it
    # remaps to Backspace/Tab/Enter), so an ungated `lower_l?` answers to a redraw-reflex ^L —
    # switching pages, and with it discarding a half-typed search — while ^K pops focus to the
    # strip. Neither should be claimed here at all; both belong to the global keymap.
    private def nav_key(ev : Termisu::Event::Key) : Symbol?
      key = ev.key
      return :escape if key.escape?
      return :left if key.left?
      return :right if key.right?
      return :up if key.up?
      return :down if key.down?
      return nil if ev.ctrl? || ev.alt?
      case
      when key.lower_h? then :left
      when key.lower_l? then :right
      when key.lower_k? then :up
      when key.lower_j? then :down
      end
    end

    def set_preedit(text : String) : Bool
      @help.set_search_preedit(text)
    end

    def handle_wheel(step : Int32) : Bool
      page_move(step) # About is static; the other two scroll
      true
    end

    def shortcut_hints(menu : HintRow::Menu? = nil) : HintRow
      row = HintRow.new(@host.session.registry)
      row.arrows("Scroll") unless about_page?
      if @help.searching?
        row.note("Type to search")
        row.add("Esc", "Clear", :exit)
      else
        row.arrows("Pages", :primary, horizontal: true)
        row.add("/", "Search") unless about_page?
        row.binding("app.palette", "Palette")
        row.add("Tab/Esc", "Tabs", :exit, compact: "Esc")
      end
      row
    end
  end
end
