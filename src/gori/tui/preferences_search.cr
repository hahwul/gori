require "./empty_guidance"
require "./text_field"
require "./viewport"
require "./frame"
require "./hint_row"

module Gori::Tui
  # Search and pending changes share a field list and its mouse geometry.
  # Reviews hold display strings only. Edits stay in the underlying forms.
  class PreferencesSearch
    record Hit, group : Int32, focus : Int32, label : String, path : String,
      terms : String = "", aliases : String = "", description : String = "", change : {String, String}? = nil

    # The settings list is fixed for the lifetime of a search. Fold
    # descriptions once, only when a term needs description matching.
    private getter folded_descriptions : Array(String) { @all.map(&.description.downcase) }
    getter? reviewing : Bool
    getter query = TextField.new
    getter matches : Array(Hit)
    @words = [] of String
    # Only the result list escapes the search. Reuse the staging indices.
    @direct = [] of Int32
    @descriptions = [] of Int32
    @aliases = [] of Int32
    # Each label or path is drawn repeatedly until the query changes.
    # Limit retained labels even when scrolling through many settings.
    @folded = {} of String => String
    private record PathLabel, width : Int32, group : String, group_width : Int32
    @paths = {} of String => PathLabel
    @match_colors : Array(Color)?
    @count : String?
    @preview : {Int32, String}?
    @selected = 0
    @scroll = 0

    def initialize(@all : Array(Hit), @reviewing = false)
      @matches = @all
    end

    def selected : Hit?
      @matches[@selected]?
    end

    def move(delta : Int32) : Nil
      index = (@selected + delta).clamp(0, {@matches.size - 1, 0}.max)
      return if index == @selected
      @selected = index
      @count = nil
      @preview = nil
    end

    def edit(ev : Termisu::Event::Key) : Nil
      before = @query.value
      @query.handle_edit_key(ev)
      return if before == @query.value
      @scroll = @selected = 0
      @count = nil
      @preview = nil
      @folded.clear
      words = @query.value.downcase.split
      return if words == @words
      @words = words
      @matches = @words.empty? ? @all : ranked_matches
    end

    private def ranked_matches : Array(Hit)
      # Prefer names and choices, then descriptions, then broad section aliases.
      @direct.clear
      @descriptions.clear
      @aliases.clear
      @all.each_with_index do |hit, i|
        case match_kind(hit, i)
        when :direct      then @direct << i
        when :description then @descriptions << i
        when :alias       then @aliases << i
        end
      end
      direct = Array(Hit).new(@direct.size + @descriptions.size + @aliases.size)
      @direct.each { |i| direct << @all[i] }
      @descriptions.each { |i| direct << @all[i] }
      unless @aliases.empty?
        unless direct.empty?
          paths = Set(String).new
          direct.each { |hit| paths << hit.path }
        end
        @aliases.each do |i|
          hit = @all[i]
          next if paths.try &.includes?(hit.path)
          direct << hit if @words.size == 1 || @words.all? { |word| hit.terms.includes?(word) || hit.aliases.includes?(word) }
        end
      end
      direct
    end

    # A description can supply any missing word but never raises the hit
    # above a name match. Test each term only once for these two tiers.
    private def match_kind(hit : Hit, i : Int32) : Symbol
      kind = :direct
      @words.each do |word|
        next if hit.terms.includes?(word)
        unless folded_descriptions[i].includes?(word)
          return hit.aliases.includes?(word) ? :alias : :none
        end
        kind = :description
      end
      kind
    end

    # Pending changes still need a second line for the old and new values.
    private def row_height : Int32
      @reviewing ? 2 : 1
    end

    private def results(box : Rect) : Rect
      footer = @reviewing || @matches.empty? ? 2 : 4
      height = (box.h - 4 - footer) // row_height * row_height
      Rect.new(box.x + 2, box.y + 4, box.w - 4, height)
    end

    def at(box : Rect, mx : Int32, my : Int32) : Hit?
      rows = results(box)
      return unless rows.contains?(mx, my)
      size = rows.h // row_height
      offset = (my - rows.y) // row_height
      top = Viewport.scroll_to_show(@selected, @scroll, size, @matches.size)
      @matches[top + offset]?
    end

    def render(screen : Screen, box : Rect, standalone : Bool) : Nil
      rows = results(box)
      separator = @reviewing ? "/" : " / "
      count = @count ||= @matches.empty? ? "0" : "#{@selected + 1}#{separator}#{@matches.size}"
      if @reviewing
        screen.text(rows.x, box.y + 2, "Ctrl+S Save all", Theme.focus_gold, Theme.panel, width: rows.w - count.size - 1)
      else
        screen.text(rows.x + 1, box.y + 2, "/", Theme.focus_gold, Theme.panel, Attribute::Bold)
        @query.render(screen, rows.x + 3, box.y + 2, rows.w - count.size - 5, true, Theme.text_bright, Theme.panel)
      end
      screen.text(rows.right - count.size, box.y + 2, count, Theme.muted, Theme.panel)
      Frame.tee_divider(screen, box, box.y + 3, Theme.panel, @reviewing ? Theme.border : Theme.focus_gold)
      render_matches(screen, rows)
      return unless hit = selected
      if @reviewing
        screen.text(rows.x, box.bottom - 2, "↵ edit · esc back", Theme.muted, Theme.panel, width: rows.w) if standalone
      else
        render_preview(screen, rows, hit)
      end
    end

    private def render_preview(screen : Screen, rows : Rect, hit : Hit) : Nil
      screen.hline(rows.x + 1, rows.bottom, rows.w - 2, bg: Theme.panel)
      width = rows.w - 4
      cached = @preview
      unless cached && cached[0] == width
        cached = @preview = {width, preview(hit, width)}
      end
      draw_match(screen, rows.x + 2, rows.bottom + 1, cached[1], width, Theme.text, Theme.panel)
      preview_hints.draw(screen, rows.x + 2, rows.bottom + 2, width)
    end

    private getter preview_hints : HintRow do
      hints = HintRow.new
      hints.arrows("Select")
      hints.add("Enter", "Go to setting", :essential, compact: "↵", compact_action: "Go")
      hints
    end

    # A description-only hit can be well past the first line. Keep the matching
    # word in view, with a little context and room for the ellipses.
    private def preview(hit : Hit, width : Int32) : String
      text = hit.description
      return "" if width <= 0
      return text if Screen.draw_width_upto(text, width + 1) <= width
      lead = (split = text.byte_index(" — ")) ? text.byte_slice(0, split) : text
      visible = Screen.fit(lead, width)
      lower = nil
      if word = @words.find { |term| !hit.terms.includes?(term) && !(lower ||= visible.downcase).includes?(term) }
        if index = text.downcase.index(word)
          room = (width - Screen.draw_width(word) - 2).clamp(0, width // 4)
          start = Screen.input_start(text, index, "", room + 1)
          return start.zero? ? text : "…#{text[start..]}"
        end
      end
      visible
    end

    private def draw_match(screen, x, y, text, width, fg, bg) : Nil
      if @words.empty?
        screen.text(x, y, text, fg, bg, width: width)
        return
      end
      visible = Screen.fit(text, width)
      colors = nil
      unless visible.empty?
        @folded.clear if @folded.size >= 128
        lower = @folded[visible] ||= visible.downcase
        @words.each do |word|
          start = 0
          while index = lower.index(word, start)
            unless colors
              buffer = @match_colors
              if buffer && buffer.size >= visible.size
                buffer.fill(fg, 0, visible.size)
              else
                buffer = @match_colors = Array.new(visible.size, fg)
              end
              colors = buffer
            end
            colors.fill(Theme.focus_gold, index, word.size)
            start = index + 1
          end
        end
      end
      screen.styled_text(x, y, visible, colors, fg, bg, width: width)
    end

    # Preserve the label first, falling back to the group alone on narrow cards.
    private def draw_result(screen, rows, y, hit, fg, bg) : Nil
      width = rows.w - 4
      room = width - Screen.draw_width(hit.label) - 2
      if room > 0
        path = hit.path
        label = @paths[path] ||= path_label(path)
        size = label.width
        if size > room
          path = label.group
          size = label.group_width
        end
        draw_match(screen, rows.right - 2 - size, y, path, size, Theme.muted, bg) if size <= room
      end
      draw_match(screen, rows.x + 2, y, hit.label, width, fg, bg)
    end

    # Reserve room for each side, even if a path is longer than the card.
    private def path_label(path : String) : PathLabel
      size = Screen.draw_width(path)
      return PathLabel.new(size, path, size) unless split = path.byte_index(" › ")
      group = path.byte_slice(0, split)
      PathLabel.new(size, group, Screen.draw_width(group))
    end

    private def draw_change(screen, rect, change, bg) : Nil
      before, after = change
      if before == after
        screen.text(rect.x, rect.y, "Changed (hidden)", Theme.muted, bg, width: rect.w)
        return
      end
      room = rect.w - 3
      half = room // 2
      budget = room - {half, Screen.draw_width_upto(after, half)}.min
      left = {Screen.draw_width_upto(before, budget), budget}.min
      screen.text(rect.x, rect.y, before, Theme.muted, bg, width: left)
      screen.text(rect.x + left, rect.y, " → ", Theme.text, bg)
      screen.text(rect.x + left + 3, rect.y, after, Theme.focus_gold, bg, width: room - left)
    end

    private def render_matches(screen : Screen, rows : Rect) : Nil
      if @matches.empty?
        EmptyGuidance.new("No matching settings", "Try a field or section name.", "Back to Settings",
          Shortcut.new("Esc", "esc")).render(screen, rows, bg: Theme.panel)
        return
      end
      size = rows.h // row_height
      @scroll = Viewport.scroll_to_show(@selected, @scroll, size, @matches.size)
      size.times do |i|
        hit = @matches[@scroll + i]? || break
        active = @scroll + i == @selected
        y = rows.y + row_height * i
        bg = active ? Theme.accent_bg : Theme.panel
        screen.fill(Rect.new(rows.x, y, rows.w, row_height), bg)
        screen.text(rows.x, y, "▎", @reviewing ? Theme.accent : Theme.focus_gold, bg) if active
        fg = active ? Theme.text_bright : Theme.text
        if change = hit.change
          screen.text(rows.x + 2, y, hit.label, fg, bg, width: rows.w - 2)
          draw_change(screen, Rect.new(rows.x + 2, y + 1, rows.w - 2, 1), change, bg)
        else
          draw_result(screen, rows, y, hit, fg, bg)
        end
      end
    end
  end
end
