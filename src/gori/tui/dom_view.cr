require "./screen"
require "./theme"
require "./frame"
require "./viewport"
require "./highlight"
require "./read_pane"
require "./row_filter"
require "./empty_guidance"
require "./shortcut"
require "../store"

module Gori::Tui
  # One sub-tab of the DOM tab: the rows of one kind (writes to sinks, or message listeners)
  # over the detail of the selected one.
  class DomView
    # The newest rows held here; the table keeps up to `Store::DOM_EVENTS_CAP` and the border
    # says when there are more.
    LIMIT = 500
    # The body height from which the list and the detail are drawn together.
    SPLIT_MIN_H  = 14
    DETAIL_MIN_H =  7
    LABEL_W      =  9

    getter filter = RowFilter.new
    getter pane : Symbol = :list
    getter rows = [] of Store::DomEvent
    # Every write, or only those whose value came from outside the page.
    getter? unmatched : Bool = false

    def initialize(@kind : Dom::Kind, @registry : Verb::Registry? = nil)
      @all = [] of Store::DomEvent
      @total = 0_i64
      @hidden = 0_i64
      @selected = 0
      @scroll = 0
      @list_h = 1
      @query = ""
      @detail = ReadPane.new(wrap: true)
      @detail_of = nil.as(Store::DomEvent?)
      @lines = [] of String
      @flows = {nil.as(Int64?), nil.as(Int64?)}
      @read_at = UNREAD
      # What the list draws of each row, by row id. Every frame draws them again.
      @cells = {} of Int64 => Cells
      # Built only while filtering, bounded by the held rows and discarded on reload.
      @search = {} of Int64 => String
    end

    # --- data ---------------------------------------------------------------

    # No table's fingerprint.
    private UNREAD = {-1_i64, -1_i64, -1_i64}

    # Read the rows again only if the table moved since the last time. The shell asks on every
    # commit of any kind, and captured traffic commits all the time.
    def refresh(store : Store) : Nil
      store.dom_events_fingerprint == @read_at ? sync_detail(store) : reload(store)
    end

    def reload(store : Store) : Nil
      # Taken before the rows, so a write between the two is read again and not missed. Kept only
      # once they are read, so a failed read is tried again.
      @read_at = UNREAD
      read_at = store.dom_events_fingerprint
      @cells.clear
      @search.clear
      sourced = @kind.sink? && !@unmatched
      @all = store.dom_events(@kind, sourced: sourced, limit: LIMIT)
      @total = @all.size < LIMIT ? @all.size.to_i64 : store.dom_event_count(@kind, sourced: sourced)
      keep_selected(store, sourced) if @total > @all.size
      @hidden = sourced ? store.dom_event_count(@kind) - @total : 0_i64
      @read_at = read_at
      refilter(force: true)
      sync_detail(store)
    end

    # New rows can push the selected one out of the newest `LIMIT`. It stays, last, for as long as
    # it is selected: with the cursor on another row, the next key would act on that one.
    private def keep_selected(store : Store, sourced : Bool) : Nil
      was = selected || return
      return if @all.any? { |e| e.id == was.id }
      e = store.dom_event(was.id) || return
      @all << e unless sourced && e.source.empty?
    end

    def toggle_unmatched : Nil
      @unmatched = !@unmatched
    end

    def selected : Store::DomEvent?
      @rows[@selected]?
    end

    # The filter's text changed, or the rows did. The cursor stays on its row while that shows.
    def refilter(*, force : Bool = false) : Nil
      q = @filter.query
      return if !force && q == @query
      keep = selected.try(&.id)
      @query = q
      @rows = q.empty? ? @all : @all.select { |e| (@search[e.id] ||= haystack(e).downcase).includes?(q) }
      @selected = keep.try { |id| @rows.index { |e| e.id == id } } || @selected.clamp(0, {@rows.size - 1, 0}.max)
    end

    private def haystack(e : Store::DomEvent) : String
      "#{e.name} #{e.source} #{e.value} #{e.location} #{e.page_url} #{e.origin} #{e.message}"
    end

    def move(delta : Int32) : Nil
      @selected = (@selected + delta).clamp(0, {@rows.size - 1, 0}.max)
    end

    def select(index : Int32) : Nil
      @selected = index if 0 <= index < @rows.size
    end

    def at_top? : Bool
      @selected <= 0
    end

    def page_rows : Int32
      {@list_h - 1, 1}.max
    end

    # --- detail -------------------------------------------------------------

    def focus_pane(pane : Symbol) : Bool
      return false if pane == :detail && selected.nil?
      @pane = pane
      true
    end

    def detail_focused? : Bool
      @pane == :detail && !selected.nil?
    end

    def detail : ReadPane
      @detail
    end

    # The captured flows of the page and of the script behind the selected row.
    def flows : {Int64?, Int64?}
      @flows
    end

    # Point the detail at the selected row. A row seen again keeps the caret; another one resets
    # it. The flows are looked up here, once per row, and not in the draw. A page with none yet is
    # looked up again: its capture may come after its report.
    def sync_detail(store : Store) : Nil
      e = selected
      @pane = :list if e.nil?
      was = @detail_of
      return if e == was && (e.nil? || @flows[0])
      flows = e ? store.dom_event_flows(e) : {nil, nil}
      return if e == was && flows == @flows
      @detail_of = e
      @flows = flows
      @lines = e ? detail_lines(e) : [] of String
      @detail.source(@lines)
      @detail.reset unless e && was && e.id == was.id
    end

    private def detail_lines(e : Store::DomEvent) : Array(String)
      lines = [] of String
      if e.kind.sink?
        cut = e.value.size < e.value_size ? " (#{e.value.size} of #{e.value_size} characters)" : ""
        field(lines, "from", (e.source.presence || "nothing the page received") + cut)
        field(lines, "value", e.value)
      else
        field(lines, "check", e.name)
        field(lines, "message", e.message.empty? ? "none yet" : "from #{e.origin}\n#{e.message}")
      end
      field(lines, "page", flow_label(e.page_url, @flows[0]))
      e.frames.each_with_index do |f, i|
        at = "#{f.function.presence || "(anonymous)"}  #{f.url}:#{f.line}:#{f.column}"
        field(lines, i == 0 ? "script" : "", i == 0 ? flow_label(at, @flows[1]) : at)
      end
      field(lines, "handler", e.value) unless e.kind.sink?
      lines
    end

    private def flow_label(text : String, flow : Int64?) : String
      flow ? "#{text}  ##{flow}" : text
    end

    private def field(lines : Array(String), label : String, text : String) : Nil
      text.split('\n').each_with_index do |line, i|
        lines << "#{(i == 0 ? label : "").ljust(LABEL_W)}#{line.rstrip('\r')}"
      end
    end

    private def styled(index : Int32) : Highlight::Line
      line = @lines[index]? || ""
      return [Highlight::Span.new(line, Theme.text)] if line.size < LABEL_W
      [Highlight::Span.new(line[0, LABEL_W], Theme.muted), Highlight::Span.new(line[LABEL_W..], Theme.text)]
    end

    def copy_text : {String, String?}
      return {@detail.copy_text, nil} if detail_focused? && @detail.selection?
      return {@detail.copy_all, "all"} if detail_focused?
      e = selected || return {"", nil}
      {e.value, e.kind.sink? ? "value" : "handler"}
    end

    # --- geometry -----------------------------------------------------------

    # {list card, detail card}. A body too short for both shows the focused one.
    def cards(rect : Rect) : {Rect?, Rect?}
      return {rect, nil} if @rows.empty?
      if rect.h < SPLIT_MIN_H
        return detail_focused? ? {nil, rect} : {rect, nil}
      end
      detail_h = (rect.h * 2 // 5).clamp(DETAIL_MIN_H, 18)
      {Rect.new(rect.x, rect.y, rect.w, rect.h - detail_h), Rect.new(rect.x, rect.bottom - detail_h, rect.w, detail_h)}
    end

    # The rows of the list card: under its header, and under the filter while that is typed in.
    private def rows_rect(card : Rect) : Rect
      inner = card.inset(1, 1)
      head = 1 + (@filter.shown? ? 1 : 0)
      Rect.new(inner.x, inner.y + head, inner.w, {inner.h - head, 0}.max)
    end

    def row_at(card : Rect, mx : Int32, my : Int32) : Int32?
      area = rows_rect(card)
      return nil unless area.contains?(mx, my)
      index = Viewport.scroll_to_show(@selected, @scroll, area.h, @rows.size) + my - area.y
      index if index < @rows.size
    end

    def detail_rect(card : Rect) : Rect
      inner = card.inset(1, 1)
      Rect.new(inner.x + 1, inner.y, {inner.w - 2, 0}.max, inner.h)
    end

    # --- drawing ------------------------------------------------------------

    def render(screen : Screen, rect : Rect, focused : Bool, hooks_on : Bool, scoped : Bool) : Nil
      list, detail = cards(rect)
      list.try { |card| render_list(screen, card, focused && !detail_focused?, hooks_on, scoped) }
      detail.try { |card| render_detail(screen, card, focused && detail_focused?) }
    end

    private def render_list(screen : Screen, card : Rect, focused : Bool, hooks_on : Bool, scoped : Bool) : Nil
      Frame.card(screen, card, bg: Theme.bg, border: Frame.pane_border(focused))
      inner = card.inset(1, 1)
      return if inner.empty?
      meta_x = Frame.border_meta(screen, card, "", count_label) unless @all.empty?
      @filter.render_label(screen, Frame.after_title(card, nil), card.y, RowFilter.label_limit(card, meta_x), @all.size,
        key: {@registry, "dom.filter"})
      @filter.render_bar(screen, Rect.new(inner.x, inner.y, inner.w, 1))
      return render_empty(screen, inner, hooks_on, scoped) if @rows.empty?
      area = rows_rect(card)
      @list_h = {area.h, 1}.max
      return if area.h <= 0
      columns = Columns.for(@kind, area.w)
      draw_cells(screen, area.x, area.y - 1, columns, @kind.sink? ? SINK_HEAD : LISTENER_HEAD, Theme.muted, Theme.bg)
      @scroll = Viewport.scroll_to_show(@selected, @scroll, area.h, @rows.size)
      area.h.times do |i|
        break unless e = @rows[@scroll + i]?
        draw_row(screen, area, area.y + i, e, @scroll + i == @selected, focused, columns)
      end
      Frame.scroll_gauge(screen, area, @rows.size, @scroll, focused) do |pos|
        self.select(pos.row)
        @scroll = pos.top
      end
    end

    SINK_HEAD     = {"SINK", "FROM", "VALUE", "AT", "PAGE", "SEEN"}
    LISTENER_HEAD = {"ORIGIN CHECK", "LAST SENDER", "LAST MESSAGE", "AT", "PAGE", "SENT"}

    # Column widths of a list: the value takes what the others leave.
    record Columns, name : Int32, from : Int32, value : Int32, at : Int32, page : Int32, hits : Int32 do
      def self.for(kind : Dom::Kind, w : Int32) : Columns
        wide = w >= 110
        name = wide ? 19 : 13
        from = kind.sink? ? (wide ? 18 : 12) : (wide ? 28 : 18)
        at = wide ? 22 : 14
        page = (w // 6).clamp(10, 32)
        value = w - 2 - name - from - at - page - 5 - 5
        return new(name, from, value, at, page, 5) if value >= 10
        # Too narrow for every column: the place and the page are in the detail.
        name = {name, {w - 8, 0}.max}.min
        from = {from, {w - 9 - name, 0}.max}.min
        new(name, from, {w - 10 - name - from, 0}.max, 0, 0, 5)
      end

      def to_a : Array(Int32)
        [name, from, value, at, page, hits]
      end
    end

    private def draw_row(screen : Screen, area : Rect, y : Int32, e : Store::DomEvent, selected : Bool,
                         focused : Bool, columns : Columns) : Nil
      bg = selected ? (focused ? Theme.accent_bg : Theme.selection_dim) : Theme.bg
      screen.fill(Rect.new(area.x, y, area.w, 1), bg)
      screen.cell(area.x, y, '▎', Theme.accent, bg) if selected
      drawn = (@cells[e.id] ||= cells(e))
      draw_cells(screen, area.x, y, columns, drawn,
        selected ? Theme.text_bright : Theme.text, bg, hue(e))
    end

    private alias Cells = {String, String, String, String, String, String}

    private def cells(e : Store::DomEvent) : Cells
      from = @kind.sink? ? e.source.presence || "—" : e.origin.presence || "—"
      {e.name, from, one_line(@kind.sink? ? e.value : e.message), e.place, e.path, "×#{e.hits}"}
    end

    # A value from outside the page, and a handler that checks nothing, are what to look at.
    private def hue(e : Store::DomEvent) : Color
      return Theme.text if e.kind.sink?
      e.name == Dom::OriginCheck::NONE ? Theme.yellow : Theme.text
    end

    private def draw_cells(screen : Screen, x : Int32, y : Int32, columns : Columns,
                           cells : Cells, fg : Color, bg : Color, name_fg : Color = fg) : Nil
      cx = x + 2
      columns.to_a.each_with_index do |w, i|
        next if w <= 0
        color = i == 0 ? name_fg : i == 1 && fg != Theme.muted ? Theme.accent : i > 2 ? Theme.muted : fg
        screen.text(cx, y, cells[i], color, bg, width: w)
        cx += w + 1
      end
    end

    private def one_line(text : String) : String
      text[0, 400].gsub(/[[:cntrl:]\s]+/, ' ').lstrip
    end

    private def render_detail(screen : Screen, card : Rect, focused : Bool) : Nil
      Frame.card(screen, card, bg: Theme.bg, border: Frame.pane_border(focused))
      @detail.render(screen, detail_rect(card), focused, ->(i : Int32) { styled(i) })
    end

    # What the border's right end says: how many rows, and how many more there are.
    private def count_label : String
      held = @total > @all.size ? "newest #{{@all.size, LIMIT}.min} of #{@total}" : @all.size.to_s
      @filter.active? ? "#{@rows.size}/#{held}" : held
    end

    private def render_empty(screen : Screen, inner : Rect, hooks_on : Bool, scoped : Bool) : Nil
      if @filter.active?
        y = inner.y + (@filter.shown? ? 1 : 0)
        noun = @kind.sink? ? "writes" : "listeners"
        # Not "esc to clear": `esc` at rest goes to the strip here, and the filter stays.
        edit = "{dom.filter} edits the filter"
        line = @filter.no_match_line(noun, @registry.try { |r| Shortcut.expand(r, edit, compact: false) } || edit)
        screen.text(inner.x + 1, y, line, Theme.muted, Theme.bg, width: inner.w - 2) if y < inner.bottom
        return
      end
      guide(hooks_on, scoped).render(screen, inner.center(inner.w, {EmptyGuidance::HEIGHT, inner.h}.min), centered: true)
    end

    private def guide(hooks_on : Bool, scoped : Bool) : EmptyGuidance
      if @hidden > 0
        what = "#{Gori.plural(@hidden, "write")} matched nothing the page received."
        return EmptyGuidance.new("No write from outside the page", what, "Show them", key("dom.show-all"))
      end
      title = @kind.sink? ? "No DOM writes yet" : "No message listeners yet"
      return EmptyGuidance.new(title, "The hooks run on pages in scope only.", "Add a scope include rule in Project first") unless scoped
      return EmptyGuidance.new(title, "Adds gori's script to HTML pages in scope.", "Turn the hooks on", key("dom.hooks")) unless hooks_on
      EmptyGuidance.new(title, "Pages opened before the hooks were on need a reload.", "Browse the app through gori")
    end

    private def key(id : String) : Shortcut?
      @registry.try { |r| Shortcut.guide(r, id) }
    end
  end
end
