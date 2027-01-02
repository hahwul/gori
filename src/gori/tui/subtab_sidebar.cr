require "./chrome"
require "./frame"
require "./geometry"
require "./viewport"
require "./screen"

module Gori::Tui
  # The same split drives paint, pointer routing and the navigation axis. Measure
  # inside the optional body frame. Resizing never changes the saved preference.
  struct SubtabSidebar
    getter rect : Rect
    getter content : Rect

    def self.layout(tab : Symbol?, inner : Rect) : self?
      return unless tab && Settings.subtab_sidebars.includes?(tab.to_s)
      return if inner.w < 74 || inner.h < 5
      width = (inner.w // 5).clamp(20, 32)
      # Preserve the rule for filter hints, pending edits and Steps/DOM state.
      # Other fixed-page tabs can give the entire height to the workspace.
      rule = {:project, :target, :probe, :oast, :help, :rewriter}.includes?(tab) ? 0 : 1
      new(Rect.new(inner.x, inner.y, width, inner.h),
        Rect.new(inner.x + width, inner.y + rule, inner.w - width, inner.h - rule))
    end

    def initialize(@rect : Rect, @content : Rect)
    end

    def header : Rect
      Rect.new(rect.x, rect.y, rect.w - 1, 1)
    end

    # Keep absolute indices, including across a filtered gap. Scroll only at
    # the edges and reclaim the empty tail after a close or resize.
    private def window(count : Int32, active : Int32, previous : Int32, hidden : Set(Int32)?)
      indices = hidden && !hidden.empty? ? (0...count).reject { |i| hidden.includes?(i) } : nil
      total = indices ? indices.size : count
      pos = indices ? (indices.index(active) || 0) : active
      capacity = rect.h - 1
      start = Viewport.scroll_to_show(pos, previous, capacity, total)
      {indices, start, total}
    end

    def index_at(mx : Int32, my : Int32, count : Int32, active : Int32, previous : Int32, hidden : Set(Int32)? = nil) : Int32?
      return unless rect.contains?(mx, my) && my > rect.y && mx < rect.right - 1
      indices, start, total = window(count, active, previous, hidden)
      pos = start + my - rect.y - 1
      return unless pos < total
      indices ? indices[pos] : pos
    end

    private def render_header(screen : Screen, focused : Bool, find : Bool, total : Int32) : Nil
      rule = content.y > rect.y
      screen.cell(rect.x + 1, rect.y, Frame::TL, Theme.border, Theme.bg)
      screen.hline(rect.x + 2, rect.y, rect.w - 3)
      screen.cell(rect.right - 1, rect.y, rule ? '┬' : Frame::TR, Theme.border, Theme.bg)
      screen.hline(content.x, rect.y, content.w) if rule

      title = find ? " ⌕ Sub-tabs " : " Sub-tabs "
      x = screen.text(rect.x + 3, rect.y, title, focused ? Theme.focus_gold : Theme.muted, attr: Attribute::Bold)
      count = " #{total} "
      left = rect.right - 2 - count.size
      screen.text(left, rect.y, count, Theme.muted) if left > x
    end

    def render(screen : Screen, labels : Array(String), active : Int32, focused : Bool, previous : Int32,
               hidden : Set(Int32)? = nil, *, find : Bool = false, marked : Set(Int32)? = nil) : Int32
      indices, start, total = window(labels.size, active, previous, hidden)
      screen.fill(rect, Theme.bg)
      render_header(screen, focused, find, total)
      screen.rule_column(rect.right - 1, rect.y + 1, rect.h - 1, Theme.border, Theme.bg)
      last = {start + rect.h - 1, total}.min
      rows = Rect.new(rect.x, rect.y + 1, rect.w - 1, rect.h - 1)
      if seek = screen.on_subtab_seek
        Frame.scroll_gauge(screen, rows, total, start, focused, solid: false) do |position|
          # The track counts visible rows. Its target is an absolute tab.
          seek.call(indices ? indices[position.row] : position.row, position.top)
        end
      else
        Frame.scroll_gauge(screen, rows, total, start, focused, solid: false)
      end
      (start...last).each do |pos|
        i = indices ? indices[pos] : pos
        row = Rect.new(rows.x, rows.y + pos - start, rows.w, 1)
        Chrome.render_sidebar_row(screen, row, labels[i], active == i, focused, marked.try(&.includes?(i)) || false)
      end
      start
    end
  end
end
