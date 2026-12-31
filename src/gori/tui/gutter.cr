require "./screen"
require "./theme"

module Gori::Tui
  # Left line-number gutter for the multi-line HTTP message views (Repeater request/
  # response, History detail). Pairs with ^G go-to-line so the target line is
  # legible. Hex panes are excluded — they already carry an offset column.
  module Gutter
    # Column width for a view with `total` lines: digit count (min 2) + 1 trailing
    # gap, so the numbers never touch the content.
    def self.width(total : Int32) : Int32
      columns = 3
      # Negative totals are not line counts. Preserve the signed width
      # for callers working with a sentinel.
      return {total.to_s.size, 2}.max + 1 if total < 0
      while total >= 100
        total //= 10
        columns += 1
      end
      columns
    end

    # Draw the 1-based number for 0-based `line` right-justified in a `w`-wide gutter
    # at (x, y); the current line is brightened. Returns the content start x.
    def self.draw(screen : Screen, x : Int32, y : Int32, line : Int32, w : Int32, current : Bool = false) : Int32
      return x + w if w <= 0 || y < 0 || y >= screen.height
      fg = current ? Theme.text : Theme.muted
      number = line + 1
      # Preserve Screen#text clipping and ellipsis on narrow gutters.
      if number < 0 || w < width(number) || x + w > screen.width
        screen.text(x, y, number.to_s.rjust(w - 1), fg, width: w)
        return x + w
      end
      digits = uninitialized Char[10]
      count = 0
      loop do
        digits[count] = ('0'.ord + number % 10).chr
        count += 1
        number //= 10
        break if number.zero?
      end
      pad = w - 1 - count
      pad.times { |i| screen.cell(x + i, y, ' ', fg) }
      count.times { |i| screen.cell(x + pad + i, y, digits[count - 1 - i], fg) }
      x + w
    end
  end
end
