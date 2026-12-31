require "./screen"
require "./theme"
require "./frame"
require "../verb"
require "./shortcut"
require "./viewport"
require "./action_context"
require "./space_menu"

module Gori::Tui
  # The command palette overlay (Ctrl-P). Its empty-query browse is the GORI-WIDE app-control
  # surface: settings, capture, scope/rules, tab navigation, quit … (the Global-scope verbs),
  # in a curated order. A TYPED query also searches the focused tab's own actions (#1282) —
  # the same set the space menu would offer here (`ActionContext`, `Registry#for_view`), minus
  # its one-letter narrowing, so a chord-only action is found too. They rank ahead of the
  # Global matches under a THIS TAB header, each row showing its fast path, so search teaches
  # the one-keypress route rather than replacing it. The space menu keeps no query line.
  # Fuzzy-filters the registry; the chosen verb runs through the SAME Verb::Definition#call
  # path as a keybinding (P1 — no separate code path). Pure input/state + rendering; the
  # Runner owns capture, open/close + execute.
  class PaletteState
    # Group headers, drawn only while a query has tab matches — the empty browse and a query
    # that finds nothing in the tab keep the flat list they always had.
    TAB_HEADER = "THIS TAB"
    APP_HEADER = "APP"

    # A fixed set of examples can use the same search, input and rendering as
    # a session without opening a project or constructing an execution context.
    record Sample, tab : Array(Verb::Definition), browse : Array(Verb::Definition), search : Array(Verb::Definition)
    alias Source = Verb::ExecContext | Sample

    getter query : String
    getter results : Array(Verb::Definition)
    getter selected : Int32

    def initialize(@registry : Verb::Registry)
      @query = ""
      @qcx = 0 # caret into @query
      @results = [] of Verb::Definition
      @selected = 0
      @preedit = ""
      @scroll = 0 # top visible row — keeps the selection on-screen past the fold
      # The focused tab's actions, captured at ^P (see #capture) and ranked per keystroke.
      @tab_all = [] of Verb::Definition
      @other_panes = [] of Verb::Definition
      @suggestion = nil.as(Verb::Definition?)
      @tab_titles = {} of String => String
      @area_label = nil.as(String?)
      @banner = nil.as(String?)
      @tab_count = 0 # leading @results entries that are tab matches
      # ^P was pressed with the strip or the tab bar focused, where the SUB-TABS rows are at
      # level 1 rather than inside Sub-tabs… (#1274), so their hint drops the `T`.
      @strip_focus = false
    end

    # Take the focused tab's actions from `here`, evaluated against `ctx` NOW — the Runner
    # calls this before the palette takes @overlay, because availability (and a row's
    # state-dependent title, "Close 3 sub-tabs") reads the overlay/focus state the palette is
    # about to change. The typed query then filters this fixed list; the Runner re-checks a
    # picked tab row in the state it will run in. nil ⇒ Global only.
    def capture(here : ActionContext?, ctx : Verb::ExecContext) : Nil
      # Check availability once at capture. Other panes supply hints only.
      if here
        @tab_all, @other_panes = @registry.for_scope(here.scope, ctx).partition do |verb|
          Verb::Registry.in_view?(verb.section, here.section, here.subtabs)
        end
      else
        @tab_all.clear
        @other_panes.clear
      end
      @tab_titles.clear
      (@tab_all + @other_panes).each do |verb|
        if title = ctx.space_menu_title(verb.id)
          @tab_titles[verb.id] = title unless title == verb.title
        end
      end
      @area_label = here && here.section != :common ? SpaceMenu.section_label(here.section) : nil
      @banner = here.try(&.banner)
      @strip_focus = here ? Verb::Registry::SUBTAB_SECTIONS.includes?(here.section) && here.subtabs : false
    end

    # Whether `verb` was listed as one of the focused tab's actions (not a Global row).
    def tab_verb?(verb : Verb::Definition) : Bool
      @tab_all.includes?(verb)
    end

    # How many of the leading results are tab matches (0 on the empty browse).
    getter tab_count : Int32

    # The card title — the captured banner ("3 MARKED") joins it while tab rows are listed, so
    # a batch action is never a surprise (#442). The browse lists no tab rows, so it reads as
    # it always has.
    def title : String
      (banner = @banner) && @tab_count > 0 ? "COMMANDS · #{banner}" : "COMMANDS"
    end

    def reset(ctx : Source) : Nil
      @tab_all = ctx.tab.dup if ctx.is_a?(Sample)
      @query = ""
      @qcx = 0
      @selected = 0
      @preedit = ""
      refresh(ctx)
    end

    @query_undo = LineUndo.new

    def append(ch : Char, ctx : Source) : Nil
      @query, @qcx = LineEdit.insert(ch, @query, @qcx, @query_undo)
      @selected = 0
      @preedit = ""
      refresh(ctx)
    end

    def backspace(ctx : Source) : Nil
      return if @qcx == 0
      @query, @qcx = LineEdit.apply(:backspace, @query, @qcx, @query_undo)
      @selected = 0
      refresh(ctx)
    end

    # ↑/↓ over the results, and the caret edits beyond a character at a time — ⌃/⌥←→ by
    # word, Home/End, Delete, ⌥⌫ (`LineEdit`, the `/` bars' keymap) and the bare ←/→. True
    # when `ev` was one of them; the list is re-scored only when the text changed, so a
    # motion keeps the cursor row.
    def edit(ev : Termisu::Event::Key, ctx : Source) : Bool
      key = ev.key
      if key.up?
        move(-1)
      elsif key.down?
        move(1)
      elsif act = LineEdit.action(ev)
        @query, @qcx = LineEdit.apply(act, @query, @qcx, @query_undo)
        @preedit = ""
        if LineEdit.mutating?(act)
          @selected = 0
          refresh(ctx)
        end
      elsif key.left?
        @qcx = LineEdit.move(@query, @qcx, -1)
      elsif key.right?
        @qcx = LineEdit.move(@query, @qcx, 1)
      else
        return false
      end
      true
    end

    # IME composing text, drawn (underlined) at the caret without touching the
    # committed query — same model as TextArea. Cleared when a char commits.
    def set_preedit(text : String) : Nil
      @preedit = text
    end

    def move(delta : Int32) : Nil
      return if @results.empty?
      @selected = (@selected + delta).clamp(0, @results.size - 1)
    end

    def selected_verb : Verb::Definition?
      @results[@selected]?
    end

    # Empty query: the curated Global browse (`Registry#browse_palette`). Typed: the tab's
    # matches first, then Global's, each group fuzzy-ranked on its own — a tab action is
    # what the operator is most likely looking for from inside the tab, and a score that
    # interleaved the two would move rows between groups on every keystroke.
    #
    # Once any row says the query (`Registry.strong?`), the rows that only scatter it drop out
    # of both groups, so the group order stays and `cert` no longer opens on Clear history.
    # With no such row the scattered ones stay — `stp` still finds what an abbreviation
    # means — but the cursor starts on the first one that destroys nothing.
    def refresh(ctx : Source) : Nil
      # Rank and select against the same words even when a pasted title
      # contains extra spaces. Keep the original input and caret intact.
      query = @query.split.join(' ')
      tab = query.empty? ? [] of Verb::Definition : @registry.rank(@tab_all, query, titles: @tab_titles)
      app = app_rows(ctx, query)
      q = query.downcase # `cert ` on the way to `cert path` is still `cert`
      said = ->(v : Verb::Definition) { Verb::Registry.strong?(v, q, @tab_titles[v.id]?) }
      scattered = !q.empty? && tab.none?(&said) && app.none?(&said)
      unless q.empty? || scattered
        tab.select!(&said)
        app.select!(&said)
      end
      @tab_count = tab.size
      @results = tab + app
      @suggestion = if @results.empty? && q.size >= 2
                      @registry.rank(@other_panes, query, titles: @tab_titles).find(&said)
                    end
      @selected = initial_selection(q, scattered) if @selected.zero?
      @selected = @selected.clamp(0, {@results.size - 1, 0}.max)
    end

    private def initial_selection(query : String, scattered : Bool) : Int32
      if scattered
        return @results.index { |v| !v.group.in?(:danger, :wipe) } || 0
      end
      # Preserve tab priority for single words and literal phrases. When the
      # tab matches only separated words ("Open response in browser"), start
      # on an exact app title ("Open browser") without moving either group.
      return 0 unless query.includes?(' ') && 0 < @tab_count < @results.size
      @results.each_with_index do |v, i|
        title = (@tab_titles[v.id]? || v.title).downcase
        return 0 if i < @tab_count && title.includes?(query)
        return i if title == query
      end
      0
    end

    private def app_rows(ctx : Verb::ExecContext, query : String) : Array(Verb::Definition)
      @registry.for_scope(Verb::Scope::Global, ctx, query)
    end

    private def app_rows(sample : Sample, query : String) : Array(Verb::Definition)
      query.empty? ? sample.browse : @registry.rank(sample.search, query)
    end

    # Inverts render's centered-box math: same w/h clamp + centering as render.
    # Returns an empty Rect (w/h 0) when too small to draw (render's early-return).
    def overlay_box(area : Rect) : Rect
      w = {area.w - 4, 60}.min
      # The compact card uses the full height if needed for its query and one result.
      h = {(area.h - 2).clamp(4, 16), area.h}.min
      return Rect.new(0, 0, 0, 0) if w < 10 || h < 4
      x = area.x + (area.w - w) // 2
      y = area.y + (area.h - h) // 2
      Rect.new(x, y, w, h)
    end

    # Renders a centered overlay box within `area`.
    def render(screen : Screen, area : Rect) : Nil
      box = overlay_box(area)
      if box.empty?
        Overlay.too_small(screen, area, "palette too small")
        return
      end
      w = box.w
      Frame.card(screen, box, title, border: Theme.border_focus)

      # Query line, with preedit underlined at the caret.
      screen.text(box.x + 2, box.y + 1, "›", Theme.accent, Theme.panel)
      screen.input_line(box.x + 4, box.y + 1, @query, @qcx, @preedit, Theme.text_bright, Theme.panel, width: w - 6)
      # The browse lists app commands only, so say the search reaches further: a tab's
      # chord-only and palette-only actions are found by name and nowhere listed here.
      if (hint = search_hint) && @query.empty? && @preedit.empty?
        screen.text(box.x + 6, box.y + 1, hint, Theme.muted, Theme.panel, width: {w - 8, 0}.max)
      end

      top = list_top(box)
      Frame.tee_divider(screen, box, box.y + 2) if top > box.y + 2

      if @results.empty?
        draw_miss(screen, box, top)
        return
      end
      list_h = box.bottom - 1 - top
      rows = display_rows
      ensure_visible(rows, list_h)
      # Resolve chords through the EFFECTIVE keymap (user override → OS profile → default)
      # so a rebind is reflected here — the palette is the app's discovery surface. Uses the
      # SAME filtered set the dispatch keymap does (Hotkeys.rebindable_overrides), so the
      # column can never advertise a chord that dispatch drops. Parsed once, not per row.
      overrides = Hotkeys.rebindable_overrides(@registry)
      (0...list_h).each do |i|
        break unless row = rows[@scroll + i]?
        ry = top + i
        if idx = row[1]
          draw_entry(screen, box, ry, idx, overrides)
        else
          screen.text(box.x + 3, ry, "─ #{row[0]} ─", Theme.muted, Theme.panel, width: box.w - 4)
        end
      end
    end

    private def draw_miss(screen : Screen, box : Rect, top : Int32) : Nil
      if other = @suggestion
        pane = SpaceMenu.section_label(other.section)
        screen.text(box.x + 3, top, "Try #{pane}", Theme.accent, Theme.panel, width: box.w - 4)
        if top + 1 < box.bottom - 1
          screen.text(box.x + 3, top + 1, @tab_titles[other.id]? || other.title, Theme.muted, Theme.panel, width: box.w - 4)
        end
      else
        message = @area_label ? "No match · try another pane" : "no commands match"
        screen.text(box.x + 3, top, message, Theme.muted, Theme.panel, width: box.w - 4)
      end
    end

    # The empty query line's placeholder, or nil without captured tab actions.
    def search_hint : String?
      return nil if @tab_all.empty?
      "Search #{@area_label || "this tab"} (#{@tab_all.size}) + app"
    end

    # One result row at `ry`: selection bar, category sigil, title, and the hint column.
    private def draw_entry(screen : Screen, box : Rect, ry : Int32, idx : Int32,
                           overrides : Hash(String, Array(Verb::Chord))) : Nil
      verb = @results[idx]
      active = idx == @selected
      bg = Frame.row_band(screen, box, ry, active, prefilled: true)
      # Category sigil — a colour-coded glyph grouping the command by kind
      # (navigation »/action ▸/settings ≡/system ×) so the list reads at a glance.
      # Drawn at a fixed column with the title one cell past it, so a width-1 or
      # width-2 glyph both stay aligned.
      glyph, gfg = category_badge(verb.category)
      screen.cell(box.x + 3, ry, glyph, gfg, bg)
      title_fg = active ? Theme.text_bright : Theme.text
      hint = fast_path(verb, overrides, tab: idx < @tab_count)
      title_x = box.x + 5
      hint_x = box.right - 2
      if label = hint.try(&.fit(hint_x - title_x - 9))
        hint_x -= Screen.draw_width(label)
        screen.text(hint_x, ry, label, active ? Theme.focus_gold : Theme.text, bg, Attribute::Bold)
      end
      screen.text(title_x, ry, @tab_titles[verb.id]? || verb.title, title_fg, bg, width: {hint_x - title_x - 1, 0}.max)
    end

    # Leave room for the title before choosing the key's spelling.
    private def fast_path(verb : Verb::Definition, overrides : Hash(String, Array(Verb::Chord)), *, tab : Bool) : Shortcut?
      if chord = Hotkeys.binding_for(@registry, verb.id, overrides)
        return Shortcut.chord(chord)
      end
      Shortcut.menu(@registry, verb.id, strip_focus: @strip_focus) if tab
    end

    # The drawn rows: `{header, nil}` or `{"", index into @results}`. Flat — one row per
    # result, no header — unless a typed query matched tab actions (see TAB_HEADER).
    private def display_rows : Array({String, Int32?})
      rows = [] of {String, Int32?}
      if @tab_count > 0
        rows << {TAB_HEADER, nil}
        (0...@tab_count).each { |i| rows << {"", i} }
        rows << {APP_HEADER, nil} if @results.size > @tab_count
        (@tab_count...@results.size).each { |i| rows << {"", i} }
      else
        @results.each_index { |i| rows << {"", i} }
      end
      rows
    end

    # Maps a verb category to its palette sigil + colour. Pure presentation, so it
    # lives here rather than on the Category enum (which stays Theme-free data). The
    # glyphs are BMP, non-emoji, and render single-width — per the glyph-decoration
    # notes — and the colours come from the active theme so they re-theme for free.
    private def category_badge(cat : Verb::Category) : {Char, Color}
      case cat
      in Verb::Category::Navigation then {'»', Theme.accent}
      in Verb::Category::Action     then {'▸', Theme.green}
      in Verb::Category::Settings   then {'≡', Theme.orange}
      in Verb::Category::System     then {'·', Theme.muted} # neutral: a red `×` read as close or danger on `Guided tour`
      end
    end

    # Scroll the visible window so the selection stays on-screen (the list can be taller
    # than the box). Adjusted at render time because the row count is only known here.
    # `rows` is the FUZZY-FILTERED list the draw loop walks — every keystroke on the query
    # rebuilds it shorter under the same @scroll, which is what the tail clamp catches. The
    # selection is found by its DRAWN row, so a group header above it is counted. The first
    # entry's header stays on screen with it when both rows fit.
    private def ensure_visible(rows : Array({String, Int32?}), h : Int32) : Nil
      at = rows.index { |r| r[1] == @selected } || 0
      at = 0 if h > 1 && at == 1 && @tab_count > 0
      @scroll = Viewport.scroll_to_show(at, @scroll, h, rows.size)
    end

    private def list_top(box : Rect) : Int32
      box.y + (box.h == 4 ? 2 : 3)
    end

    # The result index under (mx,my), or nil outside the rows drawn by render.
    def row_at(box : Rect, mx : Int32, my : Int32) : Int32?
      return nil if box.empty?
      top = list_top(box)
      return nil if mx < box.x + 1 || mx >= box.right - 1
      return nil if my < top || my >= box.bottom - 1
      display_rows[@scroll + my - top]?.try(&.[1])
    end

    # Selects a result by index (clamped), mirroring move/ensure_visible bounds.
    def set_selected(idx : Int32) : Nil
      return if @results.empty?
      @selected = idx.clamp(0, @results.size - 1)
    end
  end
end
