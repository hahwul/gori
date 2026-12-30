require "./screen"
require "./theme"
require "./frame"

module Gori::Tui
  # Read-only canonical hex dump: `offset  hh hh … hh  |ascii|`, 16 bytes/row, or 8 in a pane
  # too narrow for 16 (half of a 120-column split is).
  # Windowed — only the visible rows are formatted, so dumping a multi-MiB body is
  # cheap (no precompute, just per-visible-row string building).
  module HexView
    COLS = 16

    # Bytes per row in a pane `width` wide. A row that did not fit was cut at the pane's edge,
    # and its last bytes were neither shown nor known to be missing.
    def self.cols(width : Int32) : Int32
      width >= 10 + COLS * 3 ? COLS : COLS // 2 # the offset column, the hex cells, the mid-row gap
    end

    def self.rows(size : Int32, cols : Int32 = COLS) : Int32
      size <= 0 ? 0 : (size - 1) // cols + 1
    end

    # Draw rows [scroll, scroll + rect.h) of `data` into `rect`.
    def self.render(screen : Screen, rect : Rect, data : Bytes, scroll : Int32) : Nil
      return if rect.w < 1 || rect.h < 1
      if data.empty?
        screen.text(rect.x, rect.y, "(no body)", Theme.muted)
        return
      end
      cols = cols(rect.w)
      total = rows(data.size, cols)
      (0...rect.h).each do |i|
        row = scroll + i
        break if row >= total
        draw_row(screen, rect.x, rect.y + i, data, row, rect.w, cols)
      end
    end

    private def self.draw_row(screen : Screen, x : Int32, y : Int32, data : Bytes, row : Int32, width : Int32, cols : Int32) : Nil
      off = row * cols
      screen.text(x, y, off.to_s(16, precision: 8), Theme.muted, width: width)
      return if width <= 10

      count = Math.min(data.size - off, cols)
      hex = String.build(cols * 3 + 1) do |s|
        cols.times do |j|
          if j < count
            data[off + j].to_s(s, 16, precision: 2)
            s << ' '
          else
            s << "   "
          end
          s << ' ' if j == 7
        end
      end
      screen.text(x + 10, y, hex, Theme.text, width: width - 10)
      start = 11 + hex.bytesize
      return if start >= width

      ascii = String.build(count + 2) do |s|
        s << '|'
        data[off, count].each { |b| s << (0x20 <= b <= 0x7e ? b.unsafe_chr : '.') }
        s << '|'
      end
      screen.text(x + start, y, ascii, Theme.muted, width: width - start)
    end
  end
end
