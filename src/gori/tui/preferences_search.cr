require "./empty_guidance"
require "./text_field"
require "./viewport"
require "./frame"

module Gori::Tui
  # A projection of the host's selectable settings. The search holds only
  # labels and positions. Working values and the form cursor stay in the view.
  class PreferencesSearch
    record Hit, group : Int32, focus : Int32, label : String, path : String, terms : String, aliases : String

    getter query = TextField.new
    getter matches : Array(Hit)
    @selected = 0
    @scroll = 0

    def initialize(@all : Array(Hit))
      @matches = @all
    end

    def selected : Hit?
      @matches[@selected]?
    end

    def move(delta : Int32) : Nil
      @selected = (@selected + delta).clamp(0, {@matches.size - 1, 0}.max)
    end

    def edit(ev : Termisu::Event::Key) : Nil
      before = @query.value
      @query.handle_edit_key(ev)
      return if before == @query.value
      words = @query.value.downcase.split
      direct, others = @all.partition { |hit| words.all? { |word| hit.terms.includes?(word) } }
      # A field or option match outranks a broad section alias.
      paths = direct.map(&.path).to_set
      others.each do |hit|
        next if hit.aliases.empty? || paths.includes?(hit.path)
        direct << hit if words.all? { |word| hit.terms.includes?(word) || hit.aliases.includes?(word) }
      end
      @matches = direct
      @scroll = @selected = 0
    end

    # Two lines keep the field name visible even when the path is long.
    private def results(box : Rect) : Rect
      Rect.new(box.x + 2, box.y + 4, box.w - 4, (box.h - 6) // 2 * 2)
    end

    def at(box : Rect, mx : Int32, my : Int32) : Hit?
      rows = results(box)
      return unless rows.contains?(mx, my)
      top = Viewport.scroll_to_show(@selected, @scroll, rows.h // 2, @matches.size)
      @matches[top + (my - rows.y) // 2]?
    end

    def render(screen : Screen, box : Rect, standalone : Bool) : Nil
      Frame.card(screen, box, "FIND SETTING", border: Theme.border_focus)
      rows = results(box)
      count = @matches.empty? ? "0" : "#{@selected + 1}/#{@matches.size}"
      screen.text(rows.x, box.y + 2, "/", Theme.accent, Theme.panel)
      @query.render(screen, rows.x + 2, box.y + 2, rows.w - count.size - 3, true, Theme.text_bright, Theme.panel)
      screen.text(rows.right - count.size, box.y + 2, count, Theme.muted, Theme.panel)
      Frame.tee_divider(screen, box, box.y + 3, Theme.panel, Theme.border)
      render_matches(screen, rows)
      if standalone && !@matches.empty?
        screen.text(rows.x, box.bottom - 2, "↵ focus · esc back", Theme.muted, Theme.panel, width: rows.w)
      end
    end

    private def render_matches(screen : Screen, rows : Rect) : Nil
      if @matches.empty?
        EmptyGuidance.new("No matching settings", "Try a field or section name.", "Back to Settings",
          Shortcut.new("Esc", "esc")).render(screen, rows, bg: Theme.panel)
        return
      end
      size = rows.h // 2
      @scroll = Viewport.scroll_to_show(@selected, @scroll, size, @matches.size)
      size.times do |i|
        hit = @matches[@scroll + i]? || break
        active = @scroll + i == @selected
        y = rows.y + 2 * i
        bg = active ? Theme.accent_bg : Theme.panel
        screen.fill(Rect.new(rows.x, y, rows.w, 2), bg)
        screen.text(rows.x, y, "▎", Theme.accent, bg) if active
        screen.text(rows.x + 2, y, hit.label, active ? Theme.text_bright : Theme.text, bg, width: rows.w - 2)
        screen.text(rows.x + 2, y + 1, hit.path, Theme.muted, bg, width: rows.w - 2)
      end
    end
  end
end
