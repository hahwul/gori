require "./screen"
require "./theme"

module Gori::Tui
  # Five Peaks in Gold and the full-screen scenes. Two by four
  # Braille dots per cell give a nearly square pixel on a terminal grid.
  class PickerWallpaper
    private record Cell, x : Int32, y : Int32, glyph : Char, fg : Color

    DOTS  = {1, 8, 2, 16, 4, 32, 64, 128}
    BAYER = {0, 8, 2, 10, 12, 4, 14, 6, 3, 11, 1, 9, 15, 7, 13, 5}
    FADE  = 8

    @cells = [] of Cell
    @key : Tuple(Int32, Int32, UInt32, Bool)?
    @scene : String?

    def initialize(@ascii : Bool = ConsoleGlyphs.ascii?, *, name = "gold")
      @scene = SCENES[name] unless name == "gold"
    end

    # The picker repaints on a 50 ms poll. Keep only the inked cells and
    # reuse their strings and settled colours throughout the idle loop.
    def draw(screen : Screen, frame : Int32, *, preview : Rect? = nil) : Nil
      return if frame <= 0
      area = preview || Rect.new(0, 0, screen.width, screen.height)
      return if area.empty?
      key = {area.w, area.h, Theme.revision, !preview.nil?}
      if @key != key
        reset_cells(area, !preview.nil?)
        if scene = @scene
          compose_scene(scene, area.w, area.h, !preview.nil?)
        else
          compose(area.w, area.h)
        end
        @key = key
      end
      bg = Theme.bg
      @cells.each do |cell|
        fg = frame >= FADE ? cell.fg : Theme.blend(cell.fg, bg, frame / FADE)
        screen.cell(area.x + cell.x, area.y + cell.y, cell.glyph, fg, bg)
      end
    end

    # Array#clear keeps its buffer. If the previous drawing held over
    # a full native scene and even twice the new canvas would be smaller,
    # reserve just one new canvas instead of retaining the oversized grid.
    private def reset_cells(area, preview) : Nil
      slots = area.w.to_i64 * area.h
      # Dot pooling can fill most cells of a thumbnail. Bound the
      # initial reservation even if the caller supplies a huge canvas.
      if @key.nil? && @scene && preview
        @cells = Array(Cell).new({slots, 2048}.min.to_i)
      elsif @cells.size > COLS * ROWS && @cells.size // 2 > slots
        @cells = Array(Cell).new(slots.to_i)
      else
        @cells.clear
      end
    end

    # Original art at 160x45 cells (160x48 minus the footer). Each row-major
    # cell is four bytes: a Braille dot mask followed by its R, G and B.
    # Keep the complete scene so the thumbnail has no picker-shaped hole.
    COLS   = 160
    ROWS   =  45
    SCENES = Hash(String, String).new.tap do |scenes|
      {% for name, _ in Gori::Settings::PICKER_SCENES %}
        scenes[{{ name }}] = {{ read_file("#{__DIR__}/wallpapers/#{name.id}.bin") }}
      {% end %}
    end

    private def compose_scene(scene, w, h, preview) : Nil
      return scale(scene, Rect.new(0, 0, w, h)) if preview
      box, _ = ProjectPicker.card_metrics(w, h)
      return if box.x < 9 || h < 18
      # The 50-column card stays the same width when the window shrinks.
      # Fit each flank in the remaining space so the sun and planet stay whole.
      rows = {h - 3, box.x}.min
      area = Rect.new(0, (h - 3 - rows) // 2, w, rows)
      scale(scene, area, box)
    end

    private def scale(scene, area, box : Rect? = nil) : Nil
      light = Theme.luma(Theme.bg) > 0.5
      # At the original dimensions a destination cell covers exactly
      # the eight dots of one source cell, in the same bit order.
      if area.w == COLS && area.h == ROWS
        return paint_native(scene, area, box, light)
      end
      xs = columns(area.w, box)
      area.h.times do |row|
        y = area.y + row
        # The four vertical footprints are shared by every cell in this row.
        ys = StaticArray(Range(Int32, Int32), 4).new { |i| span(row * 4 + i, ROWS, area.h) }
        area.w.times do |x|
          fade = box ? clearance(x, y, box) : 1.0
          next if fade.zero?
          mask, offset, strength = sample(scene, x, xs, ys)
          next if strength * fade < 17
          paint(scene, x, y, mask, offset, fade, light, strength)
        end
      end
    end

    private def paint_native(scene, area, box, light) : Nil
      ROWS.times do |row|
        y = area.y + row
        COLS.times do |x|
          offset = (row * COLS + x) * 4
          mask = scene.byte_at(offset).to_i
          next if mask.zero?
          fade = box ? clearance(x, y, box) : 1.0
          paint(scene, x, y, mask, offset, fade, light) unless fade.zero?
        end
      end
    end

    private def columns(w, box)
      Array.new(w * 2) do |dot|
        if box && w < COLS
          margin = (COLS - box.w) // 2
          if dot < box.x * 2
            span(dot, margin, box.x)
          elsif dot >= box.right * 2
            span(dot - box.right * 2, margin, w - box.right, (COLS - margin) * 2)
          else
            start = dot + (margin - box.x) * 2
            start...(start + 1)
          end
        else
          span(dot, COLS, w)
        end
      end
    end

    # Fade toward the logo, list and tags. Leave a gutter on narrow screens too.
    private def clearance(x, y, box) : Float64
      dx = {box.x - x - 1, x - box.right, 0}.max
      dy = {y - box.bottom - ProjectPicker::DETAIL_ROWS + 1, 0}.max * 2
      return 0.0 if dx == 0 && dy == 0
      radius = {box.x // 3, 9}.min
      # Points beyond the fade band have full intensity on both themes.
      return 1.0 if dx >= radius || dy >= radius
      {Math.hypot(dx, dy) / radius, 1.0}.min ** 0.82
    end

    # Downsample at dot resolution. Keep thin lines and isolated stars by
    # collecting all source dots in each footprint. The brightest sets the ink.
    private def sample(scene, x, columns, rows)
      mask = best = offset = 0
      DOTS.each_with_index do |bit, i|
        xs = columns[x * 2 + i % 2]
        ys = rows[i // 2]
        ys.each do |sy|
          base = (sy // 4) * (COLS * 4)
          pair = (sy % 4) * 2
          xs.each do |sx|
            pos = base + (sx // 2) * 4
            next if (scene.byte_at(pos) & DOTS[pair + sx % 2]) == 0
            mask |= bit
            # A channel at 255 cannot be beaten. Keep the first
            # strongest colour on ties. Every remaining destination
            # dot still needs a hit, but only one.
            break if best == 255
            next if best > 0 && pos == offset
            strength = {scene.byte_at(pos + 1), scene.byte_at(pos + 2), scene.byte_at(pos + 3)}.max
            if strength > best
              best = strength
              offset = pos
              break if best == 255
            end
          end
          break if best == 255 && (mask & bit) != 0
        end
      end
      {mask, offset, best}
    end

    private def span(dot, source, target, offset = 0)
      first = offset + dot * source // target
      first...{first + 1, offset + (dot + 1) * source // target}.max
    end

    private def paint(scene, x, y, mask, offset, fade, light, strength = nil)
      r = scene.byte_at(offset + 1)
      g = scene.byte_at(offset + 2)
      b = scene.byte_at(offset + 3)
      unless strength
        strength = {r, g, b}.max
        return if strength * fade < 17
      end
      # Preserve the hue but reverse the intensity on light backgrounds.
      color = if light
                hue = Color.rgb(r // 2, g // 2, b // 2)
                Theme.blend(hue, Theme.bg, fade * (strength / 255))
              else
                # The untinted parts of a dark scene already hold the final RGB.
                hue = Color.rgb(r, g, b)
                fade == 1.0 ? hue : Theme.blend(hue, Theme.bg, fade)
              end
      add_cell(x, y, mask, color)
    end

    private def compose(w : Int32, h : Int32) : Nil
      box, _ = ProjectPicker.card_metrics(w, h)
      # Leave the smallest panes clear rather than clipping the sun and moon.
      return if box.x < 9 || h < 18
      margin = box.x * 2
      radius = {(w * 0.046).round.to_i.clamp(4, 10), h // 4}.min
      cx = {(w * 2 * 0.108).round.to_i, margin - radius - 3}.min
      cy = (h * 4 * 0.205).round.to_i
      disc(cx, cy, radius, Theme.text)
      disc(w * 2 - 1 - cx, cy, radius, Theme.red)
      contours(w, h, margin, box.bottom + ProjectPicker::DETAIL_ROWS)
    end

    # Reserve a one-column gutter around the picker through the last tag.
    private def start_row(col, w, margin, below) : Int32
      {col, w - col - 1}.min < margin // 2 - 1 ? 0 : below
    end

    private def contours(w, h, margin, below) : Nil
      # Two rows of reflections above the notice and shortcut rows.
      shore = (h - 5) * 4 + 1
      room = shore - below * 4
      # Grow the central peak into the available space. Ease the two
      # flanking pairs down as it appears instead of snapping on resize.
      limit = {margin * 0.55, 56.0}.min
      centre = (room - 3.5).clamp(0.0, limit)
      sides = {margin * 0.45, h * 1.1, limit}.min
      sides += (centre - sides) * (centre / 20).clamp(0.0, 1.0)
      w.times do |col|
        first = start_row(col, w, margin, below)
        # On short terminals the card can cover the entire column.
        next if first > shore // 4 + 1
        left = ridge(col * 2, w, margin, sides, centre)
        right = ridge(col * 2 + 1, w, margin, sides, centre)
        landscape(col, first, shore, left, right, sides)
      end
    end

    private def disc(cx, cy, radius, hue) : Nil
      ((cx - radius) // 2..(cx + radius) // 2).each do |col|
        raster(col, (cy - radius) // 4, (cy + radius) // 4, hue) do |px, py|
          x = px - cx
          y = py - cy
          next 0.0 if x * x + y * y > radius * radius
          threshold(x, y) < 13 - 4 * y / radius ? 0.75 - 0.15 * y / radius : 0.0
        end
      end
    end

    # Sample the two columns independently. The slopes meet at the higher
    # contour, so the valleys don't double in brightness.
    private def landscape(col, first, shore, left, right, rise) : Nil
      top = {(shore - {left, right}.max) // 4, first}.max
      raster(col, top, shore // 4 + 1, Theme.focus_gold) do |x, y|
        mountain(x, shore - y, x.even? ? left : right, rise)
      end
    end

    private def ridge(x, w, margin, sides, centre) : Int32
      u = {x, 2 * w - 1 - x}.min / margin
      outer = 0.65 * peak((u - 0.35) / 0.21)
      inner = 0.86 * peak((u - 0.82) / 0.24)
      middle = centre * peak((x - w) / (w * 0.175))
      ripple = 0.55 * Math.sin(x * 0.13) + 0.35 * Math.sin(x * 0.31)
      ({sides * outer, sides * inner, middle}.max + ripple).round.to_i
    end

    private def peak(distance : Float64) : Float64
      Math.exp(-distance * distance * 0.78)
    end

    # A few broken horizontal reflections, then fine gold contours with
    # sparse ordered dithering in the shadows between them.
    private def mountain(x, y, height, rise) : Float64
      if y <= 0
        return 0.0 if y.odd?
        return 0.0 if y < -2 && Math.sin(0.15 * x + y) + Math.sin(0.053 * x + y) < -0.35
        return (0.47 + 0.05 * y) * (0.8 + 0.2 * Math.sin(0.07 * x + y))
      end
      return 0.0 if y > height
      depth = height - y
      t = depth / rise
      offset = (t * 2.2 * Math.sin(x * 0.115 + depth * 0.11)).round.to_i
      if (depth + offset) % 4 == 0
        return (0.92 - 0.60 * t) * (0.87 + 0.13 * Math.sin(0.09 * x + t * 5))
      end
      threshold(x, y) < 1.8 - 2.3 * t ? 0.29 : 0.0
    end

    # All dots in a terminal cell share the brightest dot's colour.
    private def raster(col, first, last, hue, &) : Nil
      (first..last).each do |row|
        mask = 0
        light = 0.0
        DOTS.each_with_index do |bit, i|
          tone = yield col * 2 + i % 2, row * 4 + i // 2
          next if tone <= 0
          mask |= bit
          light = tone if tone > light
        end
        add_cell(col, row, mask, Theme.blend(hue, Theme.bg, light)) unless mask.zero?
      end
    end

    private def threshold(x, y) : Int32
      BAYER[(y & 3) * 4 + (x & 3)]
    end

    private def add_cell(x, y, mask, color) : Nil
      glyph = @ascii ? " ..:-=+*#"[mask.popcount] : (0x2800 + mask).chr
      @cells << Cell.new(x, y, glyph, color)
    end
  end
end
