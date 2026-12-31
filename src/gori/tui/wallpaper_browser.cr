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
      if index = @choices.index(current)
        @selected = index
      else
        @selected = @choices.size
        @choices = @choices.dup << current
      end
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

    private record Heading, index : Int32, size : Int32, value : String, width : Int32,
      count : String, label : String
    @heading : Heading?

    private def heading(width) : Heading
      if cached = @heading
        return cached if cached.index == @selected && cached.size == @choices.size &&
                         cached.value == current && cached.width == width
      end
      count = "#{@selected + 1}/#{@choices.size}"
      label = CustomWallpaper.label(current, width - count.size - 1)
      @heading = Heading.new(@selected, @choices.size, current, width, count, label)
    end

    def render(screen : Screen, box : Rect, standalone : Bool) : Nil
      Frame.card(screen, box, "PICKER WALLPAPER", border: Theme.border_focus)
      list, canvas = panes(box)
      width = box.w - 4
      title = heading(width)
      count = title.count
      screen.text(list.x, box.y + 1, title.label, Theme.text_bright, Theme.panel)
      screen.text(list.x + width - count.size, box.y + 1, count, Theme.muted, Theme.panel)
      render_list(screen, list)
      screen.fill(canvas, Theme.bg)
      note, color = render_preview(screen, canvas)
      screen.text(list.x, box.bottom - 3, note, color, Theme.panel, width: width)
      draw_footer(screen, list.x, box.bottom - 2, width) if standalone
    end

    # The Preferences host can extend its own hints. Reuse only the
    # standalone footer, whose bindings are fixed by this browser.
    private record Footer, width : Int32, ascii : Bool, valid : Bool, row : HintRow, fitted : HintRow::Fitted
    @footer : Footer?

    private def draw_footer(screen, x, y, width) : Nil
      ascii = ConsoleGlyphs.ascii?
      valid = !choice.nil?
      footer = @footer
      unless footer && footer.width == width && footer.ascii == ascii && footer.valid == valid
        row = hints
        @footer = footer = Footer.new(width, ascii, valid, row, row.fit(width))
      end
      footer.row.draw(screen, x, y, footer.fitted)
    end

    # Keep just the visible page. Check the value too, as scrolling
    # and updates to the choices can both change the item at an offset.
    @labels = [] of {String, String}
    @label_width = 0

    private def list_label(value, offset) : String
      if saved = @labels[offset]?
        return saved[1] if saved[0] == value
      end
      label = CustomWallpaper.label(value, @label_width)
      label += "  built-in" if Settings::PICKER_WALLPAPERS.includes?(value)
      entry = {value, label}
      if offset == @labels.size
        @labels << entry
      else
        @labels[offset] = entry
      end
      label
    end

    private def render_list(screen, list) : Nil
      if @label_width != list.w - 2 || @labels.size > {list.h, @choices.size}.min
        @label_width = list.w - 2
        @labels.clear
      end
      @scroll = Viewport.scroll_to_show(@selected, @scroll, list.h, @choices.size)
      list.h.times do |offset|
        index = @scroll + offset
        break unless value = @choices[index]?
        active = index == @selected
        bg = active ? Theme.accent_bg : Theme.panel
        fg = active ? Theme.text_bright : Theme.text
        y = list.y + offset
        # Frame.card has already cleared unselected rows to Theme.panel.
        if active
          screen.fill(Rect.new(list.x, y, list.w, 1), bg)
          screen.cell(list.x, y, '▎', Theme.accent, bg)
        end
        label = list_label(value, offset)
        screen.text(list.x + 2, y, label, fg, bg, width: list.w - 2)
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
        note = String.build(56) do |io|
          io << art.width << '×' << art.height << " · " << fit
          io << " · cropped preview" if cropped
        end
        {note, rect ? Theme.muted : Theme.yellow}
      else
        gold = current == "gold"
        lines = gold ? GOLD : STARS
        draw_lines(screen, canvas, lines, gold ? GOLD_WIDTH : STARS_WIDTH)
        folder = CustomWallpaper.folder_label
        key = {gold, folder}
        if @caption_key != key
          title = gold ? "Five Peaks in Gold" : "Twinkling stars"
          @caption = "#{title} · add lowercase .txt files in #{folder}"
          @caption_key = key
        end
        {@caption, Theme.muted}
      end
    end

    # Small icons for the animated and procedural backgrounds.
    STARS = ["  .         *    .", "      +          ", " *        .   +", "    .            *", "         *   ."]
    GOLD  = [" o        /\\      O", "    /\\   /  \\  /\\", " /\\/  \\_/    \\/  \\/\\", "~~~~~~~~~~~~~~~~~~~~"]

    private STARS_WIDTH = STARS.max_of(&.bytesize)
    private GOLD_WIDTH  = GOLD.max_of(&.bytesize)
    @caption_key : {Bool, String}?
    @caption = ""

    # Clip only the thumbnail. Every line keeps its offset from the same origin.
    private def draw_lines(screen, canvas, lines, width) : Bool
      rect = canvas.center(width, lines.size)
      start = {canvas.x - rect.x, 0}.max
      return true if canvas.w <= 0 || canvas.h <= 0
      first = {canvas.y - rect.y, 0}.max
      last = {canvas.bottom - rect.y, lines.size}.min
      (first...last).each do |i|
        line = lines[i]
        next if start >= line.bytesize
        # All drawings are printable ASCII. Include one cell beyond the
        # right edge so Screen.text still knows when to add an ellipsis.
        visible = start == 0 ? line : line.byte_slice(start, canvas.w + 1)
        screen.text(rect.x + start, rect.y + i, visible, Theme.focus_gold, Theme.bg, width: canvas.w)
      end
      width > canvas.w || lines.size > canvas.h
    end
  end
end
