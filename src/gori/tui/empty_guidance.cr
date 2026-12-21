require "./shortcut"
require "./theme"

module Gori::Tui
  # First use belongs in the middle of an empty pane. A search miss or a
  # failed read belongs where the first result would have appeared.
  record EmptyGuidance, title : String, detail : String, action : String, shortcut : Shortcut? = nil do
    # Prefer a complete key and its action over a second line of explanation.
    HEIGHT = 4

    def render(screen : Screen, rect : Rect, *, centered : Bool = false,
               warning : Bool = false, bg : Color = Theme.bg) : Nil
      return if rect.empty?
      h = {HEIGHT, rect.h}.min
      y = rect.y + (!centered && rect.h > h ? 1 : 0)
      accent = warning ? Theme.yellow : Theme.focus_gold
      inset = !centered && rect.w >= 28 ? 3 : 0
      if inset > 0
        h.times { |dy| screen.cell(rect.x + 1, y + dy, '▎', accent, bg) }
      end
      area = Rect.new(rect.x + inset, y, rect.w - inset, h)
      line(screen, area, y, @title, warning ? accent : Theme.text_bright, bg, centered, Attribute::Bold)
      return if h < 2
      line(screen, area, y + 1, @detail, Theme.text, bg, centered) if h >= 3
      draw_action(screen, area, accent, bg, centered)
    end

    private def line(screen, area, y, text, fg, bg, centered, attr = Attribute::None)
      dx = centered ? {area.w - Screen.draw_width(text), 0}.max // 2 : 0
      screen.text(area.x + dx, y, text, fg, bg, attr, width: area.w - dx)
    end

    private def draw_action(screen, area, accent, bg, centered) : Nil
      y = area.bottom - 1
      unless key = @shortcut
        line(screen, area, y, @action, accent, bg, centered)
        return
      end
      # Never clip a chord or a menu path. Compact the key before the label.
      label_w = Screen.draw_width(@action)
      gap = 2
      label = key.fit(area.w - label_w - gap - 2) || key.fit(area.w - 2)
      unless label
        line(screen, area, y, @action, accent, bg, centered)
        return
      end
      width = Screen.draw_width(label) + 2 + gap + label_w
      x = area.x + (centered ? {area.w - width, 0}.max // 2 : 0)
      x = screen.text(x, y, " #{label} ", Theme.ink_on(accent), accent, Attribute::Bold) + gap
      screen.text(x, y, @action, Theme.text_bright, bg, Attribute::Bold, width: area.right - x) if x < area.right
    end
  end
end
