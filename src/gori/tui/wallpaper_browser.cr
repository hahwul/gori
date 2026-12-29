require "./custom_wallpaper"
require "./frame"
require "./hint_row"
require "./viewport"

module Gori::Tui
  # A temporary selection inside Preferences. Enter hands a value back to
  # the display form. The form owns validation and persistence as usual.
  class WallpaperBrowser
    @scroll = 0
    @selected : Int32
    @preview : PickerWallpaper | CustomWallpaper | String?

    def initialize(@choices : Array(String), current : String)
      # Keep a missing selection visible until the user chooses a replacement.
      @choices = @choices + [current] unless @choices.includes?(current)
      @selected = @choices.index!(current)
      preview
    end

    private def current : String
      @choices[@selected]
    end

    private def preview : Nil
      @preview = if Settings.custom_wallpaper_name(current)
                   CustomWallpaper.load(current)
                 elsif Settings::PICKER_SCENES.has_key?(current)
                   PickerWallpaper.new(name: current)
                 end
    end

    def choice : String?
      current unless @preview.is_a?(String)
    end

    def move(delta : Int32) : Nil
      index = (@selected + delta).clamp(0, @choices.size - 1)
      return if index == @selected
      @selected = index
      preview
    end

    def hints : HintRow
      row = HintRow.new
      row.arrows("Preview", :primary)
      row.enter("Choose", :essential) if choice
      row.add("Esc", "Back", :exit)
      row
    end

    private def panes(box : Rect) : {Rect, Rect}
      x, y, w, h = box.x + 2, box.y + 2, box.w - 4, box.h - 5
      if w >= 48
        cols = {w // 3, 26}.min
        {Rect.new(x, y, cols, h), Rect.new(x + cols + 2, y, w - cols - 2, h)}
      else
        rows = ((h - 1) // 3).clamp(2, @choices.size)
        {Rect.new(x, y, w, rows), Rect.new(x, y + rows + 1, w, h - rows - 1)}
      end
    end

    def click(box : Rect, mx : Int32, my : Int32) : Nil
      rows, _ = panes(box)
      return unless rows.contains?(mx, my)
      index = Viewport.scroll_to_show(@selected, @scroll, rows.h, @choices.size) + my - rows.y
      move(index - @selected) if index < @choices.size
    end

    def render(screen : Screen, box : Rect, standalone : Bool) : Nil
      Frame.card(screen, box, "PICKER WALLPAPER", border: Theme.border_focus)
      list, canvas = panes(box)
      width = box.w - 4
      count = "#{@selected + 1}/#{@choices.size}"
      label = CustomWallpaper.label(current, width - count.size - 1)
      screen.text(list.x, box.y + 1, label, Theme.text_bright, Theme.panel)
      screen.text(list.x + width - count.size, box.y + 1, count, Theme.muted, Theme.panel)
      render_list(screen, list)
      screen.fill(canvas, Theme.bg)
      note, color = render_preview(screen, canvas)
      screen.text(list.x, box.bottom - 3, Screen.fit(note, width), color, Theme.panel)
      hints.draw(screen, list.x, box.bottom - 2, width) if standalone
    end

    private def render_list(screen, list) : Nil
      @scroll = Viewport.scroll_to_show(@selected, @scroll, list.h, @choices.size)
      list.h.times do |offset|
        index = @scroll + offset
        break unless value = @choices[index]?
        active = index == @selected
        bg = active ? Theme.accent_bg : Theme.panel
        fg = active ? Theme.text_bright : Theme.text
        y = list.y + offset
        screen.fill(Rect.new(list.x, y, list.w, 1), bg)
        screen.cell(list.x, y, '▎', Theme.accent, bg) if active
        label = CustomWallpaper.label(value, list.w - 2)
        label += "  built-in" if Settings::PICKER_WALLPAPERS.includes?(value)
        screen.text(list.x + 2, y, Screen.fit(label, list.w - 2), fg, bg)
      end
      Frame.scroll_gauge(screen, list, @choices.size, @scroll, true, Theme.panel) do |pos|
        move(pos.row - @selected)
      end
    end

    private def render_preview(screen, canvas) : {String, Color}
      case art = @preview
      when String
        {art, Theme.yellow}
      when PickerWallpaper
        art.draw(screen, PickerWallpaper::FADE, preview: canvas)
        {Settings::PICKER_SCENES[current], Theme.muted}
      when CustomWallpaper
        cropped = draw_lines(screen, canvas, art.lines, art.width)
        rect = art.placement(screen.width, screen.height)
        fit = if rect
                rect.right < ProjectPicker.card_metrics(screen.width, screen.height).first.x ? "Left" : "Below"
              else
                "Resize for art · stars"
              end
        note = "#{art.width}×#{art.height} · #{fit}"
        note += " · cropped preview" if cropped
        {note, rect ? Theme.muted : Theme.yellow}
      else
        gold = current == "gold"
        lines = gold ? GOLD : STARS
        draw_lines(screen, canvas, lines, lines.max_of(&.size))
        title = gold ? "Five Peaks in Gold" : "Twinkling stars"
        {"#{title} · add lowercase .txt files in #{CustomWallpaper.folder_label}", Theme.muted}
      end
    end

    # Small icons for the animated and procedural backgrounds.
    STARS = ["  .         *    .", "      +          ", " *        .   +", "    .            *", "         *   ."]
    GOLD  = [" o        /\\      O", "    /\\   /  \\  /\\", " /\\/  \\_/    \\/  \\/\\", "~~~~~~~~~~~~~~~~~~~~"]

    # Clip only the thumbnail. Every line keeps its offset from the same origin.
    private def draw_lines(screen, canvas, lines, width) : Bool
      rect = canvas.center(width, lines.size)
      start = {canvas.x - rect.x, 0}.max
      lines.each_with_index do |line, i|
        y = rect.y + i
        next unless canvas.y <= y < canvas.bottom && start < line.bytesize
        screen.text(rect.x + start, y, line.byte_slice(start), Theme.focus_gold, Theme.bg, width: canvas.w)
      end
      width > canvas.w || lines.size > canvas.h
    end
  end
end
