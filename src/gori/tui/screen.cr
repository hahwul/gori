require "termisu"
require "./theme"
require "../unicode_reveal"
require "../ascii_bytes"
require "./console_glyphs"
require "./scrollbars"
require "./char_seek"

module Gori::Tui
  # These assigned ranges contain only ordinary two-column letters.
  # Combining jamo, punctuation, selectors and compound glyphs still go
  # through the full Unicode rules.
  private module WideLetter
    @[AlwaysInline]
    def self.includes?(cp : Int32) : Bool
      0x4e00 <= cp <= 0x9fff || 0xac00 <= cp <= 0xd7a3 ||
        0x3041 <= cp <= 0x3096 || 0x30a1 <= cp <= 0x30fa
    end
  end

  private module DisplayScalar
    # A complete three-byte scalar can go through the same width
    # table directly. Defer invalid bytes and clusters to the reader.
    @[AlwaysInline]
    def self.three_bytes(g : String, offset : Int32) : Int32?
      a, b, c = g.byte_at(offset), g.byte_at(offset + 1), g.byte_at(offset + 2)
      return unless 0xe0 <= a <= 0xef && (b & 0xc0) == 0x80 && (c & 0xc0) == 0x80
      # Exclude overlong sequences and UTF-16 surrogates.
      return if (a == 0xe0 && b < 0xa0) || (a == 0xed && b >= 0xa0)
      ((a.to_i & 15) << 12) | ((b.to_i & 63) << 6) | (c.to_i & 63)
    end
  end

  # The cell sink Screen draws into. TermisuBackend targets the real terminal;
  # a recording backend is used in specs to assert what was rendered.
  abstract class Backend
    # `grapheme` may be a single Char or a full grapheme cluster String (for
    # composed emoji, etc.). Implementations must pass through to the underlying
    # buffer which handles display width (including full-width CJK/Hangul).
    abstract def put(x : Int32, y : Int32, grapheme : Char | String, fg : Color, bg : Color, attr : Attribute) : Nil
    abstract def size : {Int32, Int32}

    # Screen already measured this cluster while fitting the text.
    def put_cluster(x : Int32, y : Int32, glyph : String, width : Int32, fg : Color, bg : Color, attr : Attribute) : Nil
      put(x, y, glyph, fg, bg, attr)
    end

    # Present the accumulated frame to the terminal. `sync` forces a full repaint
    # (after a resize / external clear) instead of a diff. Recording backends
    # (specs, benches) render eagerly per `put`, so the default is a no-op — only
    # the double-buffered TermisuBackend needs to flush its diff here.
    def flush(sync : Bool = false) : Nil
    end

    # Re-fit to new terminal dimensions, driven by the `Resize` event so the backend
    # tracks the SAME dims termisu resized its own buffer to (never a racing live
    # ioctl). No-op for recording backends, which size themselves at construction.
    def resize(w : Int32, h : Int32) : Nil
    end

    # Blank `w` cells from (x, y) in `bg` — what `Screen#fill` does per row, and the first
    # thing every frame does to the whole screen. The default is the per-cell path, so a
    # recording backend needs nothing; `TermisuBackend` overrides it with a grid write that
    # skips the glyph work a blank never needs (see there). Same contract as `put` for the
    # trailing half of a wide glyph the span lands on: the orphaned lead is cleared.
    def fill_span(x : Int32, y : Int32, w : Int32, fg : Color, bg : Color) : Nil
      w.times { |i| put(x + i, y, ' ', fg, bg, Attribute::None) }
    end

    def fill_rect(x : Int32, y : Int32, w : Int32, h : Int32, fg : Color, bg : Color) : Nil
      h.times { |dy| fill_span(x, y + dy, w, fg, bg) }
    end

    # A run of one-column box drawing glyphs, already clipped by Screen.
    def rule_span(x : Int32, y : Int32, w : Int32, fg : Color, bg : Color) : Nil
      w.times { |i| put(x + i, y, "─", fg, bg, Attribute::None) }
    end

    def block_span(x : Int32, y : Int32, w : Int32, fg : Color, bg : Color, attr : Attribute) : Nil
      w.times { |i| put(x + i, y, "█", fg, bg, attr) }
    end

    # One column of the card border or scroll indicator.
    def rule_column(x : Int32, y : Int32, h : Int32, heavy : Bool, fg : Color, bg : Color) : Nil
      glyph = heavy ? "┃" : "│"
      h.times { |i| put(x, y + i, glyph, fg, bg, Attribute::None) }
    end

    # Screen already checked that every byte is printable ASCII and
    # clipped the run. Recording backends can keep the per-cell path.
    def ascii_span(x : Int32, y : Int32, bytes : Bytes, fg : Color, bg : Color, attr : Attribute) : Nil
      bytes.each_with_index { |byte, i| put(x + i, y, Screen::ASCII_CELL[byte], fg, bg, attr) }
    end

    # Foreground indices refer to the original characters, including
    # those clipped off the left edge of the screen.
    def styled_ascii_span(x : Int32, y : Int32, bytes : Bytes, fg : Color, bg : Color,
                          colors : Array(Color), offset : Int32) : Nil
      bytes.each_with_index do |byte, i|
        put(x + i, y, Screen::ASCII_CELL[byte], colors[offset + i]? || fg, bg, Attribute::None)
      end
    end

    # Captured and edited text opts out of classic-console ASCII substitution.
    # Recording backends never substitute, so the default just yields.
    def draw_verbatim(&)
      yield
    end
  end

  # The production backend for a real terminal. Rather than forwarding every `put`
  # straight to termisu's `set_cell` — which, per cell, walks the grapheme twice and
  # allocates a fresh String (measured at ~1.8 MB and ~2.3 ms for a single 200×50
  # frame, dwarfing gori's own draw code at ~15 µs) — this accumulates the frame into
  # its own cell grid and, on `flush`, forwards ONLY the cells that changed since the
  # last frame. That collapses the per-frame `fill`-then-draw double write into one
  # write per net-changed cell and skips every unchanged cell (the whole chrome during
  # a body-only scroll; the whole screen during a spinner / clock / cursor tick),
  # eliminating the per-frame allocation churn for partial updates. termisu still does
  # its own front/back diff underneath; we simply stop feeding it no-op work.
  #
  # Generic over the terminal type `T` (duck-typed: `set_cell(x, y, Char | String, *, fg, bg,
  # attr)`, `render`, `sync`, `size`) purely so specs can drive the real diff + wide-char
  # logic against a recording double — `Termisu.new` needs a live `/dev/tty` that CI lacks.
  # In production `T` is `Termisu`, monomorphized with zero overhead.
  class TermisuBackend(T) < Backend
    # Both grids store ordinary cells inline and compare their style and text.
    # `cont` marks the trailing column of a wide (2-column) grapheme: termisu creates
    # that column implicitly from the lead cell, so a continuation is never forwarded.
    private struct GridCell
      # Bits 0..24 hold foreground, 25..49 background, 50..57 the
      # named attribute flags and bit 63 the wide-cell continuation.
      # This leaves one reference and one UInt64 per grid position.
      private RGB     = 1_u32 << 24
      private ANSI256 = 1_u32 << 16
      private MASK    = (1_u64 << 25) - 1
      private COLOURS = (1_u64 << 50) - 1
      private CONT    = 1_u64 << 63

      # Keep all 16 bits for raw attributes outside the eight named
      # flags. Only those exceptional values need a separate object.
      private class RawGlyph
        getter text : String
        getter attr : Attribute

        def initialize(@text : String, @attr : Attribute)
        end

        def_equals @text, @attr
      end

      def self.inline?(attr : Attribute) : Bool
        attr.value <= UInt8::MAX
      end

      @glyph : String | RawGlyph
      @style : UInt64

      def initialize(grapheme : String, fg : Color, bg : Color, attr : Attribute, cont : Bool = false)
        @glyph = GridCell.inline?(attr) ? grapheme : RawGlyph.new(grapheme, attr)
        @style = encode(fg).to_u64 | (encode(bg).to_u64 << 25) | (attr.value.to_u8!.to_u64 << 50)
        @style |= CONT if cont
      end

      def cont? : Bool
        (@style & CONT) != 0
      end

      def attr : Attribute
        if g = @glyph.as?(RawGlyph)
          g.attr
        else
          Attribute.new((@style >> 50).to_u8!.to_u16)
        end
      end

      def grapheme : String
        g = @glyph
        g.is_a?(String) ? g : g.text
      end

      # Only used by ascii_span after checking inline? once per run.
      def ascii=(text : String)
        @glyph = text
      end

      # Styled ASCII spans retain one background and use no attributes.
      def styled_ascii(text : String, color : Color) : Nil
        @glyph = text
        @style = (@style & ~MASK) | encode(color).to_u64
      end

      private def encode(c : Color) : UInt32
        if c.mode.rgb?
          RGB | (c.r.to_u32 << 16) | (c.g.to_u32 << 8) | c.b.to_u32
        else
          # Both palettes accept -1 for the default colour.
          (c.mode.ansi256? ? ANSI256 : 0_u32) | (c.index + 1).to_u32
        end
      end

      private def decode(code : UInt32) : Color
        if code >= RGB
          Color.rgb((code >> 16).to_u8!, (code >> 8).to_u8!, code.to_u8!)
        elsif code >= ANSI256
          Color.ansi256((code - ANSI256).to_i - 1)
        else
          Color.ansi8(code.to_i - 1)
        end
      end

      def fg : Color
        decode((@style & MASK).to_u32)
      end

      def bg : Color
        decode(((@style >> 25) & MASK).to_u32)
      end

      # The cell termisu holds where nothing (or a cleared wide glyph) is drawn: exactly
      # `Termisu::Cell.default` (a space, default fg/bg). Used for the initial/resized grid
      # and to mirror termisu clearing an orphaned wide-glyph column, so the two stay
      # byte-identical there. (Color.white is termisu's default fg — its ANSI index 7.)
      BLANK = new(Screen::ASCII_CELL[32], Color.white, Color.default, Attribute::None)

      # No drawable cell has an empty glyph without being a continuation.
      UNKNOWN = new("", Color.white, Color.default, Attribute::None)

      # Termisu derives the second column from its lead. This marker
      # is never sent to the terminal and needs no style of its own.
      TRAILING = new("", Color.white, Color.default, Attribute::None, cont: true)

      def same_colours?(other : GridCell) : Bool
        (@style & COLOURS) == (other.@style & COLOURS)
      end

      def ==(other : GridCell) : Bool
        @style == other.@style && (@glyph.same?(other.@glyph) || @glyph == other.@glyph)
      end
    end

    def initialize(@term : T, *, @ascii : Bool = ConsoleGlyphs.ascii?)
      @w, @h = @term.size
      @back = Array(GridCell).new(@w * @h, GridCell::BLANK)
      @front = Array(GridCell).new(@w * @h, GridCell::BLANK)
      @spans = Array({Int32, Int32}).new(@h, {@w, 0})
      @dirty_top = @h
      @dirty_bottom = 0
      @full = true # first flush forwards the whole frame
      @verbatim = false
    end

    def draw_verbatim(&)
      previous = @verbatim
      @verbatim = true
      begin
        yield
      ensure
        @verbatim = previous
      end
    end

    # The dims gori draws against. Returns the TRACKED size (updated only via `resize`,
    # driven by the Resize event), NOT a fresh `@term.size` ioctl: termisu resizes its own
    # buffer from the Resize event payload (prepare_event), so reading a live ioctl here could
    # size our grid ahead of termisu's buffer (a resize the event loop hasn't consumed yet),
    # making us address cells termisu silently drops. Staying on the event keeps them lockstep.
    def size : {Int32, Int32}
      {@w, @h}
    end

    def put(x : Int32, y : Int32, grapheme : Char | String, fg : Color, bg : Color, attr : Attribute) : Nil
      return unless x >= 0 && y >= 0 && x < @w && y < @h
      g = display_grapheme(grapheme)
      width = accepted_width(g, x)
      # 0 → termisu would reject this glyph (returns false, mutating nothing): leave the grid
      # cell untouched so it stays the fill's space, exactly the cell termisu keeps.
      return if width == 0
      write_glyph(x, y, g, width, fg, bg, attr)
    end

    def put_cluster(x : Int32, y : Int32, glyph : String, width : Int32, fg : Color, bg : Color, attr : Attribute) : Nil
      # Console substitution can change both the glyph and its width.
      return super if @ascii && !@verbatim
      return unless 0 <= x < @w && 0 <= y < @h
      return unless 1 <= width <= 2 && width <= @w - x
      write_glyph(x, y, glyph, width, fg, bg, attr)
    end

    @[AlwaysInline]
    private def write_glyph(x, y, g, width, fg, bg, attr) : Nil
      dirty_row(y, x, x + width)
      idx = y * @w + x
      # Overwriting a wide glyph's trailing (continuation) column orphans its lead at x-1;
      # termisu clears that lead to its default cell (clear_continuation_owner), so mirror it
      # or our @front caches a phantom lead the diff never repairs (e.g. an overlay landing on
      # the right half of a CJK/emoji body glyph).
      @back.unsafe_put(idx - 1, GridCell::BLANK) if x > 0 && @back.unsafe_fetch(idx).cont?
      @back.unsafe_put(idx, GridCell.new(g, fg, bg, attr))
      return if x + 1 >= @w
      ni = idx + 1
      if width == 2
        # Covering a wide lead at x+1 also releases its tail at x+2.
        # Otherwise flush skips that orphan as a continuation forever.
        if x + 2 < @w && @back.unsafe_fetch(idx + 2).cont?
          @back.unsafe_put(idx + 2, GridCell::BLANK)
        end
        # Claim the trailing column as a continuation so the earlier full-screen `fill` (which
        # wrote a space there) can't forward that space and clobber termisu's continuation cell.
        @back.unsafe_put(ni, GridCell::TRAILING)
      elsif @back.unsafe_fetch(ni).cont?
        # A narrow write over a wide glyph drawn earlier THIS frame orphans its trailing
        # continuation; termisu clears that column to its default, so mirror it here too.
        @back.unsafe_put(ni, GridCell::BLANK)
      end
    end

    private def display_grapheme(grapheme : Char | String) : String
      glyph = grapheme.is_a?(String) ? grapheme : grapheme.to_s
      # `@verbatim` is captured or edited text. The map is chrome: borders,
      # the wordmark, shortcut symbols. The same codepoint is both.
      return glyph if @verbatim
      @ascii && glyph.bytesize > 1 ? ConsoleGlyphs::ASCII.fetch(glyph, glyph) : glyph
    end

    # A full-width band cannot leave a wide glyph straddling an edge.
    # Check against the tracked dimensions too, in case Screen predates a resize.
    def fill_rect(x : Int32, y : Int32, w : Int32, h : Int32, fg : Color, bg : Color) : Nil
      return if w <= 0 || h <= 0
      # Reuse the same space as text spans so equal runs compare byte for byte.
      cell = GridCell.new(Screen::ASCII_CELL[32], fg, bg, Attribute::None)
      if x == 0 && w == @w && y >= 0 && h <= @h - y
        @back.fill(cell, y * w, h * w)
        @spans.fill({0, w}, y, h)
        @dirty_top = y if y < @dirty_top
        @dirty_bottom = y + h if y + h > @dirty_bottom
      else
        # write_band bounds the entire run within one visible row.
        write_band(x, y, w, h) { |idx, count| (@back.to_unsafe + idx).fill(count, cell) }
      end
    end

    # Clip once against the current grid, even if the drawing surface
    # still reports its old dimensions after a resize.
    private def write_band(x : Int32, y : Int32, w : Int32, h : Int32, & : Int32, Int32 ->) : Nil
      if h == 1
        write_span(x, y, w) { |idx, count| yield idx, count }
        return
      end
      left = {x, 0}.max
      right = {x.to_i64 + w, @w}.min.to_i
      top = {y, 0}.max
      bottom = {y.to_i64 + h, @h}.min.to_i
      return if left >= right || top >= bottom
      @dirty_top = top if top < @dirty_top
      @dirty_bottom = bottom if bottom > @dirty_bottom
      count = right - left
      while top < bottom
        idx = top * @w + left
        dirty_span(top, left, right)
        repair_edges(idx, left, right)
        yield idx, count
        top += 1
      end
    end

    # The bulk form of `put` for a run of blanks. `Screen#fill` paints the WHOLE screen this
    # way at the top of every frame (10 000 cells at 200×50) and ~150 more sites fill a card
    # or a selected row, so the per-cell path — `Screen#cell`'s bounds check and ASCII intern,
    # then `put`'s bounds check, `accepted_width` (a slice fetch), a `cont?` fetch and a
    # `GridCell.new` — was the frame's single largest fixed cost, spent on cells that are all
    # the same known-width-1 blank. One struct, written straight into the grid.
    #
    # The wide-glyph rule is `put`'s, applied only where it can matter: a continuation cell at
    # the span's FIRST column means its lead sits just outside on the left and is orphaned
    # (cleared, as termisu clears it); a continuation just PAST the span means its lead was
    # inside and has just been overwritten, so it is cleared too. A continuation INSIDE the
    # span is simply overwritten along with its lead.
    def fill_span(x : Int32, y : Int32, w : Int32, fg : Color, bg : Color) : Nil
      cell = GridCell.new(Screen::ASCII_CELL[32], fg, bg, Attribute::None)
      write_span(x, y, w) { |idx, count| @back.fill(cell, idx, count) }
    end

    def rule_span(x : Int32, y : Int32, w : Int32, fg : Color, bg : Color) : Nil
      cell = GridCell.new(display_grapheme("─"), fg, bg, Attribute::None)
      write_span(x, y, w) { |idx, count| @back.fill(cell, idx, count) }
    end

    def block_span(x : Int32, y : Int32, w : Int32, fg : Color, bg : Color, attr : Attribute) : Nil
      cell = GridCell.new(display_grapheme("█"), fg, bg, attr)
      write_span(x, y, w) { |idx, count| @back.fill(cell, idx, count) }
    end

    # Both line glyphs and their ASCII substitutions occupy one column.
    # write_span still handles the two halves of an underlying wide glyph.
    def rule_column(x : Int32, y : Int32, h : Int32, heavy : Bool, fg : Color, bg : Color) : Nil
      return if h <= 0
      glyph = display_grapheme(heavy ? "┃" : "│")
      cell = GridCell.new(glyph, fg, bg, Attribute::None)
      write_band(x, y, 1, h) { |idx| @back.unsafe_put(idx, cell) }
    end

    # Plain text uses one style for the entire row segment. Only the
    # glyph changes. The grid stores each cell by value.
    def ascii_span(x : Int32, y : Int32, bytes : Bytes, fg : Color, bg : Color, attr : Attribute) : Nil
      return write_raw_ascii(x, y, bytes, fg, bg, attr) unless GridCell.inline?(attr)
      cell = GridCell.new(" ", fg, bg, attr)
      write_span(x, y, bytes.size) do |idx, count, offset|
        bytes[offset, count].each_with_index do |byte, i|
          cell.ascii = Screen::ASCII_CELL[byte]
          @back.unsafe_put(idx + i, cell)
        end
      end
    end

    # An unrecognised attribute must keep all sixteen bits. Share the
    # immutable representation within a run of the same character.
    private def write_raw_ascii(x, y, bytes, fg, bg, attr) : Nil
      write_span(x, y, bytes.size) do |idx, count, offset|
        previous = bytes[offset]
        cell = GridCell.new(Screen::ASCII_CELL[previous], fg, bg, attr)
        count.times do |i|
          byte = bytes[offset + i]
          if byte != previous
            cell = GridCell.new(Screen::ASCII_CELL[byte], fg, bg, attr)
            previous = byte
          end
          @back.unsafe_put(idx + i, cell)
        end
      end
    end

    def styled_ascii_span(x : Int32, y : Int32, bytes : Bytes, fg : Color, bg : Color,
                          colors : Array(Color), offset : Int32) : Nil
      cell = GridCell.new(" ", fg, bg, Attribute::None)
      write_span(x, y, bytes.size) do |idx, count, skip|
        count.times do |i|
          glyph = Screen::ASCII_CELL[bytes[skip + i]]
          color = colors[offset + skip + i]? || fg
          cell.styled_ascii(glyph, color)
          @back.unsafe_put(idx + i, cell)
        end
      end
    end

    private def write_span(x : Int32, y : Int32, w : Int32, & : Int32, Int32, Int32 ->) : Nil
      start = x
      return unless 0 <= y < @h && w > 0
      if x < 0
        w += x
        x = 0
      end
      w = @w - x if w > @w - x
      return if w <= 0
      dirty_row(y, x, x + w)
      idx = y * @w + x
      repair_edges(idx, x, x + w)
      yield idx, w, x - start
    end

    # A span writes only single-column glyphs. Clear the other half
    # of a wide glyph if either edge cuts through it.
    private def repair_edges(idx : Int32, left : Int32, right : Int32) : Nil
      @back.unsafe_put(idx - 1, GridCell::BLANK) if left > 0 && @back.unsafe_fetch(idx).cont?
      stop = idx + (right - left)
      @back.unsafe_put(stop, GridCell::BLANK) if right < @w && @back.unsafe_fetch(stop).cont?
    end

    # The column width termisu will render `g` at (1 or 2), or 0 if termisu's set_cell would
    # REJECT it — mirroring its guards so our grid only ever holds cells termisu accepts. A
    # single byte is width-1 EXCEPT a C0 control / DEL, which termisu rejects (buffer's
    # control_char? guard); returning 0 there leaves the fill's space in @back so no stale
    # ghost cell survives when a raw control byte is drawn (e.g. an embedded tab in a body
    # line via the String-grapheme path, which is NOT space-substituted like the Char path).
    # A multibyte grapheme is rejected when it is a C1 control, a width-0 combining mark, or a
    # 2-column glyph with no room at the last column.
    private def accepted_width(g : String, x : Int32) : Int32
      if g.bytesize == 1
        b = g.to_slice[0]
        return 0 if b < 0x20_u8 || b == 0x7f_u8 # C0 control / DEL — termisu rejects it
        return 1
      end
      w = multibyte_width(g)
      w == 2 && x + 1 >= @w ? 0 : w
    end

    private def multibyte_width(g : String) : Int32
      if g.bytesize == 3 && (scalar = DisplayScalar.three_bytes(g, 0))
        return scalar_width(scalar)
      end
      reader = Char::Reader.new(g)
      cp = reader.current_char.ord
      return 0 if 0x7f <= cp <= 0x9f
      return scalar_width(cp) if reader.current_char_width == g.bytesize
      Termisu::UnicodeWidth.grapheme_width(g).to_i32
    end

    # The box, block and Braille characters in the terminal chrome
    # occupy one column. A base with any extension still uses the full
    # grapheme width, including presentation selectors.
    private def scalar_width(cp : Int32) : Int32
      return 2 if WideLetter.includes?(cp)
      return 1 if 0x2500 <= cp <= 0x259f || 0x2800 <= cp <= 0x28ff
      Termisu::UnicodeWidth.codepoint_width(cp).to_i32
    end

    # A write can also release one column on either side of a wide
    # glyph. Expand the spans at flush time, never past the row edge.
    private def dirty_row(y : Int32, start : Int32, stop : Int32) : Nil
      @dirty_top = y if y < @dirty_top
      @dirty_bottom = y + 1 if y >= @dirty_bottom
      dirty_span(y, start, stop)
    end

    private def dirty_span(y : Int32, start : Int32, stop : Int32) : Nil
      left, right = @spans.unsafe_fetch(y)
      if start < left || stop > right
        @spans.unsafe_put(y, { {left, start}.min, {right, stop}.max })
      end
    end

    # Forward the net-changed cells to termisu, then render (diff) or sync (full repaint).
    # A continuation cell is never forwarded — termisu materialises it from its lead cell.
    # The left-to-right scan order matters: termisu's `set_cell` clears the overlap of a
    # wide cell it overwrites, so forwarding a cleared lead before its (now-blank) trailing
    # column keeps our grid and termisu's buffer in agreement across width transitions.
    def flush(sync : Bool = false) : Nil
      # Reuse decoded colours between adjacent writes. A scrolling
      # text row often changes its glyphs without changing the style.
      previous = GridCell::BLANK
      fg, bg = Color.white, Color.default
      # Most cells in a full repaint already match Termisu's buffer.
      # Keep their strings for its equality check. Converting ASCII to
      # Char pays off on the changed cells in an incremental update.
      full = @full || sync
      flush_rows(full) do |x, y, b|
        unless b.same_colours?(previous)
          previous = b
          fg, bg = b.fg, b.bg
        end
        glyph = b.grapheme
        if !full && glyph.bytesize == 1 && (byte = glyph.byte_at(0)) < 128
          @term.set_cell(x, y, byte.unsafe_chr, fg: fg, bg: bg, attr: b.attr)
        else
          @term.set_cell(x, y, glyph, fg: fg, bg: bg, attr: b.attr)
        end
      end
      @full = false
      sync ? @term.sync : @term.render
    end

    private def flush_rows(full : Bool, & : Int32, Int32, GridCell -> Bool) : Nil
      y = full ? 0 : @dirty_top
      stop = full ? @h : @dirty_bottom
      retry_top = @h
      retry_bottom = 0
      while y < stop
        if flush_row(y, full) { |x, row, cell| yield x, row, cell }
          retry_top = y if y < retry_top
          retry_bottom = y + 1
        end
        y += 1
      end
      @dirty_top = retry_top
      @dirty_bottom = retry_bottom
    end

    private def flush_bounds(y : Int32, full : Bool) : {Int32, Int32}
      return {0, @w} if full
      left, right = @spans.unsafe_fetch(y)
      return {left, right} if left >= right
      left -= 1 if left > 0
      right += 1 if right < @w
      changed_run(y * @w, left, right)
    end

    private def changed_run(row : Int32, left : Int32, right : Int32) : {Int32, Int32}
      return {left, right} if right - left < 16
      return {right, right} if same_run?(row + left, right - left)
      # For sparse changes, trim matching blocks from both ends.
      while right - left >= 32 && same_run?(row + left, 32)
        left += 32
      end
      while right - left >= 32 && same_run?(row + right - 32, 32)
        right -= 32
      end
      {left, right}
    end

    # The expanded run is within the tracked row in both grids.
    # Identical bytes prove that styles and glyph references match.
    # Different references may still have equal text, so fall back to ==.
    private def same_run?(i : Int32, count : Int32) : Bool
      (@back.to_unsafe + i).memcmp(@front.to_unsafe + i, count.to_i64) == 0
    end

    # A single dirty span per row covers writes and retryable cells.
    # Don't replace its bounds until the entire row has been forwarded.
    private def flush_row(y : Int32, full : Bool, & : Int32, Int32, GridCell -> Bool) : Bool
      x, right = flush_bounds(y, full)
      retry_left, retry_right = @w, 0
      i = y * @w + x
      while x < right
        b = @back.unsafe_fetch(i)
        if full || b != @front.unsafe_fetch(i)
          # Keep rejected cells dirty even if the next frame is idle.
          if b.cont? || (yield x, y, b)
            @front.unsafe_put(i, b)
          else
            # A later write to the other half of a wide cell can erase
            # the old glyph even when this write failed. Invalidate the
            # cached value so restoring that glyph still sends it.
            @front.unsafe_put(i, GridCell::UNKNOWN)
            retry_left = x if retry_left > x
            retry_right = x + 1
          end
        end
        i += 1
        x += 1
      end
      @spans.unsafe_put(y, {retry_left, retry_right})
      retry_left < retry_right
    end

    # Re-fit both grids to new terminal dimensions. Driven by the caller's Resize-event
    # handler with the event's width/height — the SAME dims termisu already resized its
    # buffer to — so the two never diverge. `@full` forces the next flush to re-forward
    # every cell (the terminal was cleared/reflowed).
    def resize(w : Int32, h : Int32) : Nil
      return if w == @w && h == @h
      count = w * h
      blank = GridCell::BLANK
      @back = reset_grid(@back, count, blank)
      @front = reset_grid(@front, count, blank)
      @spans = reset_grid(@spans, h, {w, 0})
      @w, @h = w, h
      @dirty_top = @h
      @dirty_bottom = 0
      @full = true
    end

    # A drag can repeatedly cross the same size. Reuse a small surplus
    # and clear even the inactive tail so it cannot pin old strings.
    # The visible grid is always bounded by @w and @h.
    private def reset_grid(grid : Array(U), count : Int32, value : U) : Array(U) forall U
      if 0 <= count <= grid.size && grid.size - count <= count // 4
        grid.fill(value)
      else
        Array(U).new(count, value)
      end
    end
  end

  # Minimal immediate-mode drawing surface over a Backend: enough primitives to
  # build gori's chrome and views, nothing more (P0 — DESIGN.md §5 "minimal,
  # grow-as-needed widgets"). All writes are bounds-checked.
  class Screen
    property scrollbars : Scrollbars?
    property on_subtab_seek : Proc(Int32, Int32, Nil)?

    record PointerHit, caret : Int32, character : Int32?
    getter width : Int32
    getter height : Int32
    # Boxes the host wants to know are EMPTY. While set, `inked?` turns true the first time a
    # non-blank glyph is drawn inside one. Miss Ring stands in the body's corner only when the
    # tab drew nothing there (Runner#render). Fills and spaces do not count: a selection band
    # or a panel colour under her is not something she hides. A glyph later painted over with
    # a space still counts, so she can yield a frame she need not have.
    property watch : Array(Rect)? = nil
    getter? inked : Bool = false

    private def note_ink(x : Int32, y : Int32, g : String) : Nil
      return unless w = @watch
      return if @inked || g == " "
      # The companion must also yield when only a continuation overlaps.
      @inked = w.any? do |spot|
        spot.contains?(x, y) || (spot.x == x + 1 && spot.contains?(x + 1, y) &&
          Termisu::UnicodeWidth.grapheme_width(g) == 2)
      end
    end

    # Interned single-cell Strings for the 128 ASCII codepoints, so drawing a Char never
    # allocates a fresh 1-char String — `cell` is the universal draw primitive (a full-screen
    # fill alone is width×height calls, thousands more from text()), so `Char#to_s` per cell
    # was tens of thousands of throwaway Strings per frame. Unsafe controls are named before
    # they reach this table; the remaining ASCII entries are interned as usual.
    ASCII_CELL = Array(String).new(128) { |i| (i < 0x20 || i == 0x7f) ? " " : i.unsafe_chr.to_s }

    # The same interning for NON-ASCII single-cell glyphs — box-drawing borders (│ ─ ╭ ╮ …),
    # the scroll gauge (┃), block/marker glyphs (█ ▎ ✓ ▲ ▼ …) — which ASCII_CELL can't cover yet
    # are drawn across every frame's chrome, so `Char#to_s` per cell was a fresh String for each
    # border/gauge cell each frame. Lazily interned + capped: a burst of distinct glyphs (e.g. the
    # cursor parked over assorted CJK content) can't grow it unbounded — on overflow the whole map
    # is dropped and re-warms next frame (cheap). A class-level constant map (like ASCII_CELL) so it
    # survives Screen's per-frame rebuild; the binding is constant, the Hash it holds is the cache.
    GLYPH_CELL_CAP   = 1024
    GLYPH_CELL_CACHE = {} of Int32 => String

    def initialize(@backend : Backend)
      @width, @height = @backend.size
    end

    # Display width in terminal columns for `str`, using full Unicode East-Asian
    # + emoji rules (Hangul syllables, CJK, etc. are 2 columns). A classic Windows
    # console already advances a syllable by 2; the blank half-cell is the Latin
    # face, fixed by `ConsoleGlyphs.install_fullwidth_face`, not by a width of 1.
    def self.display_width(str : String) : Int32
      # Printable-ASCII fast path (the common case — labels, host/path, header lines):
      # every 0x20..0x7e byte is exactly one width-1 cell, so the column count IS the byte
      # count. Skips grapheme clustering + the per-glyph `g.to_s` String each call. A control
      # byte (width 0, e.g. \t/\r) or any >=0x80 byte (a multibyte lead/continuation) falls
      # through to the exact grapheme walk. Empty string → bytesize 0 (old early return).
      return str.bytesize if printable_ascii?(str)
      w = 0
      each_measured_grapheme(str) { |_, width| w += width }
      w
    end

    # Whether every byte is printable ASCII (0x20..0x7e) — one byte, one width-1 cell.
    # Shared with wrap/highlight fast paths so controls cannot take the one-cell shortcut.
    def self.printable_ascii?(str : String) : Bool
      printable_prefix?(str, str.bytesize)
    end

    # One byte of lookahead proves the last ASCII cell is a complete
    # grapheme. A combining mark or a keycap just beyond the cut must
    # take the Unicode path. Never ask for the length in characters here:
    # that can decode the entire unseen tail of a freshly loaded line.
    def self.printable_prefix?(str : String, columns : Int32) : Bool
      n = columns < str.bytesize ? columns + 1 : str.bytesize
      printable_ascii?(str.to_slice[0, n])
    end

    def self.printable_ascii?(bytes : Bytes) : Bool
      # Test eight cells at once, even on an unaligned slice of a scrolled line.
      # A high bit marks non-ASCII, subtracting 0x20 flags controls, and adding
      # one flags DEL. A borrow or carry can only start at an invalid byte, so
      # it cannot change the answer for the whole word.
      while bytes.size >= 8
        word = IO::ByteFormat::SystemEndian.decode(UInt64, bytes)
        flags = word | (word &- 0x2020202020202020_u64) | (word &+ 0x0101010101010101_u64)
        return false unless (flags & 0x8080808080808080_u64).zero?
        bytes += 8
      end
      bytes.all? { |b| b >= 0x20_u8 && b <= 0x7e_u8 }
    end

    # Count source characters and bytes separately from the displayed
    # glyph. In particular, a Prepend character and one invalid byte can
    # occupy exactly as many bytes as a single replacement character.
    def self.each_measured_grapheme(str : String, &) : Nil
      offset = 0
      each_cluster_end(str, 0) do |stop, chars, last, invalid|
        glyph = chars == 1 ? last : display_cluster(str, offset, stop, chars, invalid)
        yield glyph, visible_grapheme_width(glyph), stop, chars
        offset = stop
      end
    end

    # Only the display copy gets replacement characters. Clipping and
    # selection continue to index the unmodified source bytes.
    private def self.display_cluster(str : String, start : Int32, stop : Int32, chars : Int32, scrub : Bool = true) : String
      if chars > UnicodeReveal::SCREEN_MAX
        reader = Char::Reader.new(str, start)
        UnicodeReveal::SCREEN_MAX.times { reader.next_char }
        stop = reader.pos
      end
      glyph = str.byte_slice(start, stop - start)
      scrub ? glyph.scrub : glyph
    end

    @[AlwaysInline]
    private def self.visible_grapheme_width(ch : Char) : Int32
      return 1 if ' ' <= ch <= '~'
      # A standalone labelled character always draws as ⟨name⟩. Measure
      # the label directly, without building and segmenting the badge.
      if name = UnicodeReveal.label(ch.ord)
        return 2 + name.bytesize if printable_ascii?(name)
        return visible_grapheme_width(ch.to_s)
      end
      Termisu::UnicodeWidth.codepoint_width(ch.ord).to_i32
    end

    private def self.visible_grapheme_width(grapheme : String) : Int32
      if visible = UnicodeReveal.visible(grapheme)
        width = 0
        visible.each_grapheme do |badge_glyph|
          width += Termisu::UnicodeWidth.grapheme_width(badge_glyph.to_s)
        end
        width
      else
        Termisu::UnicodeWidth.grapheme_width(grapheme).to_i32
      end
    end

    # The CHARACTER index in `str` whose drawn cell the column `target` lands on, clamped
    # to [0, str.size] and always at a grapheme-CLUSTER START. The exact inverse of
    # `draw_width`: both walk clusters and floor each to ≥1, so `draw_width(str[0, i])`
    # and `column_for` round-trip at every boundary. Caret and click therefore agree BY
    # CONSTRUCTION rather than by two hand-matched measures happening to coincide — which
    # is the whole point of the collapse (see draw_width).
    #
    # Still a CHARACTER index, not a cluster ordinal: every caller slices with it
    # (`chain[0, chain_cx]`, `line[cx]`, `@target[0, @tcx]`) and Crystal's `String#[]` is
    # char-indexed. The collapse only narrows the REACHABLE set to cluster starts, so a
    # click can no longer drop a caret between the `e` and the combining acute of `é`.
    def self.column_for(str : String, target : Int32) : Int32
      return 0 if target <= 0
      # ASCII fast path: 1 char == 1 cluster == 1 column (see draw_width), so the column IS
      # the index. Keeps every click off the grapheme walk + its per-glyph `to_s` String.
      return {target, str.bytesize}.min if printable_prefix?(str, target)
      acc = 0
      i = 0
      each_measured_grapheme(str) do |_, width, _, chars|
        acc += {width, 1}.max
        return i if target < acc
        i += chars
      end
      i
    end

    # `column_for` for a POINTER rather than for a measurement: rounds to the NEAREST cluster
    # boundary instead of flooring to the cluster whose cell the column sits in.
    #
    # For a 1-column cluster the two are IDENTICAL (a single cell has no near half and far
    # half), so every ASCII click behaves exactly as before. The difference is a WIDE glyph —
    # a Hangul syllable, a CJK ideograph, an emoji — where flooring made the whole 2-cell
    # footprint resolve to the position BEFORE the glyph. Half of every pointer position over
    # such text therefore landed one character short: a drag from `선` to the right half of `트`
    # in `한글 선택 테스트 라인` copied `선택 테스`, and a click on the right half of `한` put
    # the caret in front of it. Every mainstream editor and terminal includes the glyph once
    # the pointer is past its midpoint.
    #
    # Kept SEPARATE from `column_for` rather than replacing it, because the other callers are
    # not pointers: `fuzzer_view` / `sitemap_view` / `comparer_view` use it to TRUNCATE a
    # string to a column budget, where rounding up would return an index whose prefix is one
    # column wider than the space it has to fit.
    def self.column_for_click(str : String, target : Int32) : Int32
      pointer_hit(str, target).caret
    end

    # A click places the caret at the nearest edge. A double-click selects the glyph
    # under the pointer, whose start can precede that edge.
    def self.pointer_hit(str : String, target : Int32, *, left : Int32 = 0, width : Int32? = nil,
                         painted : Range(Int32, Int32)? = nil) : PointerHit
      return PointerHit.new(0, nil) if target < 0
      return PointerHit.new(0, str.empty? ? nil : 0) if target == 0 && width.nil?
      # Include the pointed cell itself. Its cluster may extend past the viewport.
      cells = target < str.bytesize ? target + 1 : str.bytesize
      if printable_prefix?(str, cells)
        return ascii_hit(str.bytesize, target, left, width, painted)
      end
      acc = 0
      i = 0
      each_measured_grapheme(str) do |_, measured, stop, chars|
        w = {measured, 1}.max
        # (w + 1) // 2 keeps a 1-wide cluster flooring (its only cell is its near half) while
        # splitting a 2-wide one down the middle.
        if target < acc + w
          caret = target < acc + (w + 1) // 2 ? i : i + chars
          character = i unless clipped_pointer?(acc, w, left, width, painted.try(&.covers?(i))) { stop < str.bytesize }
          return PointerHit.new(caret, character)
        end
        acc += w
        i += chars
      end
      PointerHit.new(i, nil)
    end

    private def self.ascii_hit(size : Int32, target : Int32, left : Int32, width : Int32?,
                               painted : Range(Int32, Int32)?) : PointerHit
      character = target if target < size && !clipped_pointer?(target, 1, left, width, painted.try(&.covers?(target))) { target + 1 < size }
      PointerHit.new({target, size}.min, character)
    end

    # The renderer replaces a partial leading glyph with spaces and reserves the
    # last column for an ellipsis when the line continues past the viewport.
    def self.clipped_pointer?(col : Int32, cols : Int32, left : Int32, width : Int32?, painted : Bool? = false, & : -> Bool) : Bool
      return false unless width
      right = left + width
      col < left || col + cols > right || (!painted && width > 1 && col + cols == right && yield)
    end

    # Snap a character index to the START of the grapheme cluster holding it (the caret's
    # "round down"); an index already on a boundary is returned unchanged. Paired with
    # `cluster_end` this is how TextArea keeps `@cx` — which stays a CHARACTER index — off
    # the interior of a cluster, so `draw_width(line[0, @cx])` is single-valued and
    # `column_for` inverts it. Without the snap `draw_width` is not strictly monotone in
    # `@cx` (all 7 char indices inside a 4-person ZWJ family share one column).
    def self.cluster_start(str : String, i : Int32) : Int32
      return 0 if i <= 0
      return i if i >= str.size
      cluster_edges(str, i)[0]
    end

    # Snap up to the end of the cluster, keeping an existing boundary.
    def self.cluster_end(str : String, i : Int32) : Int32
      return 0 if i <= 0
      return str.size if i >= str.size
      cluster_edges(str, i)[1]
    end

    # Map an already clamped character index from the nearer end, or through
    # `CharSeek` when a long string has both far away. String's
    # index lookup starts from byte zero even for the last character.
    def self.byte_offset(str : String, i : Int32) : Int32
      return i if str.single_byte_optimizable?
      tail = str.size - i
      if str.bytesize >= CharSeek::MIN_BYTES && {i, tail}.min > CharSeek::STEP
        return CharSeek.byte_offset(str, i)
      end
      if i <= tail
        return str.char_index_to_byte_index(i) || raise IndexError.new
      end
      reader = Char::Reader.new(str, str.bytesize)
      tail.times { reader.previous_char }
      reader.pos
    end

    # Yield source character boundaries after start, whose byte offset
    # the caller already needs for slicing. Starting a fresh grapheme walk
    # on the suffix could change subsequent breaks in a run of flags.
    def self.each_cluster_boundary(str : String, start : Int32, start_byte : Int32, &) : Nil
      return if start >= str.size
      offset, skipped = cluster_anchor(str, start_byte, 0)
      pos = start - skipped
      each_cluster_end(str, offset) do |_, chars|
        pos += chars
        yield pos if pos > start
      end
    end

    private def self.cluster_edges(str : String, i : Int32) : {Int32, Int32}
      if str.single_byte_optimizable?
        return {i - 1, i + 1} if str.byte_at(i) == '\n'.ord && str.byte_at(i - 1) == '\r'.ord
        return {i, i}
      end
      offset, skipped = cluster_anchor(str, byte_offset(str, i), 0)
      return {i, i} if skipped == 0
      pos = i - skipped
      each_cluster_end(str, offset) do |_, chars|
        stop = pos + chars
        return {i, i} if stop == i
        return {pos, stop} if stop > i
        pos = stop
      end
      {i, i}
    end

    # Walk backwards only to a guaranteed restart point. Pairwise breaks
    # conservatively keep a run of regional indicators together. Never
    # restart after a ZWJ either: an earlier pictograph can suppress that
    # break. The forward pass resolves both cases with full Unicode state.
    # Return the byte offset and number of characters stepped back.
    private def self.cluster_anchor(str : String, offset : Int32, back : Int32) : {Int32, Int32}
      reader = Char::Reader.new(str, offset)
      right = grapheme_property(reader.current_char)
      skipped = 0
      while reader.has_previous?
        pos = reader.pos
        left = grapheme_property(reader.previous_char)
        if !left.zwj? && String::Grapheme.break?(left, right)
          return {pos, skipped} if back == 0
          back -= 1
        end
        skipped += 1
        right = left
      end
      {0, skipped}
    end

    # Printable ASCII always has the default break property, including
    # when the next codepoint joins it. Skip the Unicode table lookup.
    private def self.grapheme_property(ch : Char) : String::Grapheme::Property
      ' ' <= ch <= '~' ? String::Grapheme::Property::Any : String::Grapheme::Property.from(ch)
    end

    # Like String#each_grapheme from a known boundary, yielding the end
    # byte and character count without copying compound glyphs as we go.
    private def self.each_cluster_end(str : String, offset : Int32, &) : Nil
      reader = Char::Reader.new(str, offset)
      state = String::Grapheme::Property::Start
      previous = grapheme_property(reader.current_char)
      chars = 0
      invalid = false
      while reader.has_next?
        chars += 1
        invalid ||= !reader.error.nil?
        last = reader.current_char
        current = grapheme_property(reader.next_char)
        boundary, state = String::Grapheme.break?(previous, current, state)
        if boundary
          yield reader.pos, chars, last, invalid
          chars = 0
          invalid = false
        end
        previous = current
      end
    end

    # The glyph a block caret at character index `i` must invert. Returns a plain `Char`
    # when the cluster there is a single codepoint — so `cell` keeps its interned ASCII /
    # glyph-cache path and the caret allocates nothing on the common case — and the full
    # cluster String only when it is not. Parking on `é` (e + U+0301) or a ZWJ family has
    # to invert the WHOLE glyph; `str[i]` alone inverted its first codepoint, showing a
    # bare `e` or a lone 👨 under the caret. A space past the end (nothing to invert).
    def self.caret_glyph(str : String, i : Int32) : Char | String
      return ' ' if i < 0 || i >= str.size
      count = cluster_end(str, i + 1) - i
      reader = Char::Reader.new(str, byte_offset(str, i))
      return reader.current_char if count == 1
      start = reader.pos
      count.times { reader.next_char }
      display_cluster(str, start, reader.pos, count)
    end

    # Columns one grapheme occupies when drawn by `#text` / `Highlight.draw` and when the
    # editor caret / click-to-cursor advance over it. Width measures the visible badge for
    # unsafe codepoints, so draw, caret and pointer advance over the same columns.
    def self.grapheme_cols(g : String) : Int32
      {display_width(g), 1}.max
    end

    # Columns `str` occupies when DRAWN: `grapheme_cols` summed over grapheme CLUSTERS,
    # which is exactly how `#text` and `Highlight.draw` advance. THE column measure — the
    # caret, click-to-cursor, h-scroll clamps and tint bands all use this one, and
    # `column_for` inverts it.
    #
    # There used to be a second floored measure, `column_width`, which walked CODEPOINTS
    # instead of clusters to serve a per-codepoint caret. The two agreed on ASCII, tabs and
    # precomposed CJK and diverged only on a multi-codepoint cluster, where `column_width`
    # over-counted every codepoint past the first:
    #
    #   "a\tb"     display_width 7   (named TAB badge)        draw_width 7
    #   "👍🏽"       display_width 2   (was column_width 3)    draw_width 2   (skin tone)
    #   "👨‍👩‍👧‍👦"    display_width 2   (was column_width 11)   draw_width 2   (3 ZWJ)
    #   "한글" NFD  display_width 4   (was column_width 8)    draw_width 4   (6 jamo)
    #
    # Keeping both is what made #278 (tabs) and #285 (emoji) trade off against each other,
    # and it painted a DUPLICATE glyph past any decomposed text: the caret advanced 8
    # columns over NFD "한글" while the draw advanced 4, so `value[@cx]` was stamped four
    # cells right of where the glyph ended. `draw_width` SUBSUMES the old measure — every
    # property `column_width` existed for survives, because `grapheme_cols` measures the
    # visible badge and a tab or zero-width `U+200B`/`U+FEFF` is each its own cluster — so the
    # caret model moved onto clusters (see `column_for`, `cluster_start`)
    # and the codepoint measure is gone. `display_width` remains, and remains DIFFERENT: it
    # is visible Unicode width, measuring unsafe codepoints as badges.
    def self.draw_width(str : String) : Int32
      # ASCII fast path, and it is EXACT rather than an approximation: the only multi-char
      # ASCII grapheme cluster is CRLF, which cannot appear inside a rendered line because
      # every caller splits on '\n' first (TextArea#text= also rstrips the '\r'). So each
      # ASCII char is its own cluster and the cluster sum IS the char count. Keeps the hot
      # path off the grapheme walk + its per-glyph `g.to_s` String, as the siblings do.
      return str.size if printable_ascii?(str)
      w = 0
      each_measured_grapheme(str) { |_, width| w += {width, 1}.max }
      w
    end

    # As `draw_width`, but stops once the running width reaches `limit` (returning a value
    # ≥ limit without walking the rest). Same early-exit contract, and the same reason, as
    # `display_width_upto`: the h-scroll clamps run EVERY frame and
    # only need to know whether a line reaches the view's right edge, so a minified
    # multi-MB single line must never be measured in full. Exact for lines under `limit`.
    def self.draw_width_upto(str : String, limit : Int32) : Int32
      return 0 if str.empty? || limit <= 0
      return {str.bytesize, limit}.min if printable_prefix?(str, limit)
      w = 0
      each_measured_grapheme(str) do |_, width|
        w += {width, 1}.max
        return w if w >= limit
      end
      w
    end

    def cell(x : Int32, y : Int32, grapheme : Char | String, fg : Color, bg : Color = Theme.bg,
             attr : Attribute = Attribute::None) : Nil
      return unless x >= 0 && y >= 0 && x < @width && y < @height
      if grapheme.is_a?(Char)
        o = grapheme.ord
        if name = UnicodeReveal.label(o)
          put_badge(x, y, name, fg, bg, attr)
          return
        end
        # ASCII → interned cell; other non-ASCII interns (glyph_cell). Unsafe codepoints were
        # handled above, so neither cache receives a source control.
        g = o < 128 ? ASCII_CELL[o] : (grapheme.control? ? " " : glyph_cell(o, grapheme))
      else
        if visible = UnicodeReveal.visible(grapheme)
          put_visible(x, y, visible, fg, bg, attr)
          return
        end
        g = grapheme
      end
      put_glyph(x, y, g, fg, bg, attr)
    end

    private def put_glyph(x : Int32, y : Int32, glyph : String, fg : Color, bg : Color, attr : Attribute) : Nil
      note_ink(x, y, glyph)
      @backend.put(x, y, glyph, fg, bg, attr)
    end

    # Reuse the bracket literals and interned ASCII cells for standalone
    # labels. Direct cell writes can start right at the edge of the screen.
    private def put_badge(x : Int32, y : Int32, name : String, fg : Color, bg : Color, attr : Attribute) : Nil
      unless Screen.printable_ascii?(name)
        return put_visible(x, y, "⟨#{name}⟩", fg, bg, attr)
      end
      put_glyph(x, y, "⟨", fg, bg, attr)
      name.each_byte do |byte|
        x += 1
        return if x >= @width
        put_glyph(x, y, ASCII_CELL[byte], fg, bg, attr)
      end
      put_glyph(x + 1, y, "⟩", fg, bg, attr) if x + 1 < @width
    end

    # `cell` accepts one source grapheme, but a named badge is ordinary multi-cell text. Expand
    # that safe replacement here so neither the terminal nor the frame cache sees the original
    # format/control codepoint. Width callers use the same replacement in `display_width`.
    private def put_visible(x : Int32, y : Int32, text : String, fg : Color, bg : Color,
                            attr : Attribute) : Nil
      col = x
      text.each_grapheme do |g|
        cluster = g.to_s
        width = Termisu::UnicodeWidth.grapheme_width(cluster).to_i32
        width = 1 if width <= 0
        break if col + width > @width
        put_glyph(col, y, cluster, fg, bg, attr)
        col += width
      end
    end

    # Interned String for a non-ASCII glyph codepoint (see GLYPH_CELL_CAP): returns the cached
    # single-char String, allocating (and caching) only the first time a given glyph is drawn.
    private def glyph_cell(o : Int32, ch : Char) : String
      if s = GLYPH_CELL_CACHE[o]?
        return s
      end
      GLYPH_CELL_CACHE.clear if GLYPH_CELL_CACHE.size >= GLYPH_CELL_CAP
      GLYPH_CELL_CACHE[o] = ch.to_s
    end

    # Draw captured or edited text without classic-console ASCII substitution.
    # Chrome (`hline`, borders, the wordmark) stays on the substituting path.
    # Nesting restores the previous flag, so a verbatim body can call back in.
    def verbatim(&)
      @backend.draw_verbatim { yield }
    end

    # Draws `str` at (x, y), truncating with an ellipsis if its *display width*
    # (columns) exceeds `width` (default: to the right edge). Returns the x just
    # past the (possibly truncated) text. Properly advances for full-width chars.
    def text(x : Int32, y : Int32, str : String, fg : Color, bg : Color = Theme.bg,
             attr : Attribute = Attribute::None, width : Int32? = nil) : Int32
      limit = @width - x
      limit = width if width && width < limit
      return x if limit <= 0
      # ASCII fast path — the common case (line numbers, method/host/path, headers):
      # display width == char count, so skip fit()'s full-width pre-scan, the second
      # grapheme walk, and the truncation String builder. Same ellipsis semantics.
      if Screen.printable_prefix?(str, limit)
        return draw_ascii(x, y, str, limit, bg, attr) { fg }
      end
      draw_unicode(x, y, str, limit, bg, attr) { fg }
    end

    # Yield only whole clusters that will survive clipping. Return the byte
    # offset for an ellipsis, or nil if none is needed. The end byte tells
    # us whether an exact fit has more text without decoding the next cluster.
    protected def self.each_fitting_grapheme(str : String, limit : Int32, &) : Int32?
      start = 0
      left = limit
      each_measured_grapheme(str) do |glyph, width, stop, chars|
        cols = {width, 1}.max
        return start if cols > left || (limit > 1 && cols == left && stop < str.bytesize)
        yield glyph, cols, chars, stop
        left -= cols
        break if left == 0
        start = stop
      end
      nil
    end

    # Keep the last glyph pending until we know its neighbour. Replacing
    # a control with … can join it to a Prepend character (UAX #29 GB9b),
    # changing both the cluster's width and which colour owns the ellipsis.
    private def draw_unicode(x : Int32, y : Int32, str : String, limit : Int32, bg : Color,
                             attr : Attribute, & : Int32 -> Color) : Int32
      col = last_col = x
      index = last_index = 0
      pending = nil.as((Char | String)?)
      cut = Screen.each_fitting_grapheme(str, limit) do |glyph, cols, chars|
        if last = pending
          cell(last_col, y, last, yield(last_index), bg, attr)
        end
        pending = glyph
        last_col = col
        last_index = index
        col += cols
        index += chars
      end
      if last = pending
        if cut && !String::Grapheme.break?(Char::Reader.new(str, cut).previous_char, '…')
          joined = "#{last}…"
          cell(last_col, y, joined, yield(last_index), bg, attr)
          return last_col + Screen.grapheme_cols(joined)
        end
        cell(last_col, y, last, yield(last_index), bg, attr)
      end
      if cut
        cell(col, y, '…', yield(index), bg, attr)
        col += 1
      end
      col
    end

    # Plain and styled runs use the same clipping rule. An ellipsis inherits
    # the colour of the first omitted character, just as in the fitted run.
    private def draw_ascii(x : Int32, y : Int32, str : String, limit : Int32, bg : Color,
                           attr : Attribute, & : Int32 -> Color) : Int32
      truncate = str.bytesize > limit && limit >= 2
      draw = truncate ? limit - 1 : {str.bytesize, limit}.min
      # The caller checked the visible prefix and bounded it at the right edge.
      if 0 <= y < @height
        i = {0, -x}.max
        while i < draw
          put_glyph(x + i, y, ASCII_CELL[str.byte_at(i)], yield(i), bg, attr)
          i += 1
        end
        cell(x + draw, y, '…', yield(draw), bg, attr) if truncate
      end
      x + draw + (truncate ? 1 : 0)
    end

    # Clipped here, once per rect, so the backend's span write never has to. `Theme.text` as
    # the fg is what the per-cell path always wrote (the diff compares fg too, so a blank
    # with a different fg would count as a changed cell every frame).
    def fill(rect : Rect, bg : Color) : Nil
      x0 = {rect.x, 0}.max
      x1 = {rect.right, @width}.min
      return if x1 <= x0
      y0 = {rect.y, 0}.max
      y1 = {rect.bottom, @height}.min
      fg = Theme.text
      (y0...y1).each { |yy| @backend.fill_span(x0, yy, x1 - x0, fg, bg) }
    end

    def hline(x : Int32, y : Int32, w : Int32, ch : Char = '─',
              fg : Color = Theme.border, bg : Color = Theme.bg) : Nil
      return unless 0 <= y < @height && w > 0 && x < @width
      left = {0, x}.max
      right = {x.to_i64 + w, @width}.min.to_i
      return if right <= left
      if ch == '─' && !@watch
        @backend.rule_span(left, y, right - left, fg, bg)
      else
        (left...right).each { |col| cell(col, y, ch, fg, bg) }
      end
    end

    # Truncate `str` so its display width (columns) <= `w`, using a trailing
    # ellipsis when it doesn't fit. Grapheme-aware, and — crucially — a SINGLE bounded
    # walk that stops as soon as the running width overflows `w`, so a multi-MiB
    # single line with one non-ASCII grapheme (which takes this path) isn't fully
    # grapheme-scanned on every render frame (the old `display_width(str) <= w`
    # pre-check walked the whole string first).
    #
    # Stateless — it measures with `Screen.grapheme_cols` and never touches the buffer — so it
    # is also exposed as `Screen.fit`. A hit-test has no Screen and still has to know how wide
    # render truncated a label to; the instance form stays because every drawing caller already
    # reads as `screen.fit`.
    def fit(str : String, w : Int32) : String
      Screen.fit(str, w)
    end

    def self.fit(str : String, w : Int32) : String
      return "" if w <= 0
      if printable_prefix?(str, w)
        return str if str.bytesize <= w
        return str.byte_slice(0, 1) if w == 1
        return String.build(w - 1 + "…".bytesize) do |io|
          io.write(str.to_slice[0, w - 1])
          io << '…'
        end
      end
      cut = each_fitting_grapheme(str, w) do |_, _, _, stop|
        # Keep the original bytes even when the decoded glyph is U+FFFD.
        return str.byte_slice(0, stop) if w == 1
      end
      return str unless cut
      String.build(cut + "…".bytesize) do |io|
        io.write(str.to_slice[0, cut])
        io << '…'
      end
    end

    # IME / terminal cursor positioning support.
    # Views call this (when drawing a focused editable caret) to indicate where
    # the terminal's hardware cursor should be placed. This lets the terminal
    # emulator position its own IME preedit/composition UI (jamo, candidates)
    # at the right cell for custom input fields.
    # Runner syncs this to @term.set_cursor(...) after building the frame.
    property desired_cursor : {Int32, Int32}? = nil

    def cursor(x : Int32, y : Int32) : Nil
      @desired_cursor = (0 <= x < @width && 0 <= y < @height) ? {x, y} : nil
    end

    # Draws a single-line editable field at (x, y): the committed `value` with an
    # optional IME `preedit` (underlined composing text) inserted at column `cx`,
    # then a block caret and the synced hardware cursor. This is the shared
    # rendering used by every single-line input (Scope/Rules/Palette/History
    # query) so they all show live composition identically to the multi-line
    # TextArea. `bg` is the field background; the caret always inverts onto ACCENT.
    # `colors` (optional) gives a per-character colour for `value` — one entry per
    # character — so a caller can syntax-highlight what is being typed. The live IME
    # preedit always uses `fg`: it is not part of `value` yet, so nothing has classified
    # it. A short/absent array simply falls back to `fg` for the uncovered tail.
    # Tint the background of `line[x0...x1]` — the selection band every text pane paints
    # under its value before drawing it.
    #
    # Cluster-wise, matching the base draw and the caret. Summing draw_width over single
    # CHARS is exactly the retired per-codepoint measure: it drifts right by each cluster's
    # inflation (1 column for a skin tone, 9 for a ZWJ family), and drawing char-by-char also
    # SHREDS a cluster across cells, stranding a bare combining mark in one of its own. Span
    # edges snap outward so the tint covers whole glyphs.
    #
    # The WRAPPING panes, History detail and the Repeater request, carry a variant
    # (`paint_char_span_bg`) that takes a `row_start` and measures with `Wrap.row_col` instead;
    # this is the plain one.
    def char_span_bg(x : Int32, y : Int32, line : String, x0 : Int32, x1 : Int32, bg : Color,
                     width : Int32 = @width - x, fg : Color = Theme.text) : Nil
      right = {x + width, @width}.min
      return if x0 >= x1 || x1 <= 0 || right <= x
      # One byte of lookahead rules out a mark joining the last ASCII cell.
      # Never size or snap a distant selection endpoint just to paint this row.
      limit = {x1, right - x, line.bytesize}.min
      if Screen.printable_prefix?(line, limit)
        {x0, 0}.max.upto(limit - 1) do |i|
          cell(x + i, y, line.byte_at(i).unsafe_chr, fg, bg)
        end
        return
      end

      # Intersect the selection with whole clusters as we draw. This snaps
      # both ends outwards without copying the prefix or the selected text.
      pos = 0
      Screen.each_measured_grapheme(line) do |glyph, measured, _, chars|
        cols = {measured, 1}.max
        break if x + cols > right
        pos += chars
        cell(x, y, glyph, fg, bg) if pos > x0
        x += cols
        break if pos >= x1 || x >= right
      end
    end

    # `sel` is a half-open {from, to} CHARACTER range into `value` to tint as the selection
    # band. It is drawn HERE, between the value and the block caret, because those are the
    # only two orderings that work and a caller can only reach one of them: painting before
    # the value is what `draw_target_row` did, and `styled_run`/`Highlight.draw` both write
    # their own `bg` over every cell they touch — so that band was applied and then erased on
    # the same frame, leaving ⇧←/→ on the Repeater and Fuzzer target rows a selection that
    # copied correctly and was INVISIBLE. Painting after the whole call instead would erase
    # the caret whenever the selection grew leftward (the caret cell is inside the span then).
    #
    # The field scrolls horizontally with the caret (`Screen.input_start`): a value wider than
    # `width` used to clip at the edge with the caret, its cursor sync and any IME preedit all
    # past it, so the operator typed blind. Returns the first visible CHARACTER index, which a
    # caller that maps clicks back to a caret keeps and hands to `Screen.input_click` — the
    # offset is the last frame's, not something the click re-derives.
    #
    # `prev_start` is that same return from the field's LAST frame, for a caller that keeps it:
    # the window then holds still while the caret stays inside it (`Screen.input_window`), so a
    # drag does not move the text out from under the pointer. Without it the window is
    # recomputed from the caret alone, which is the old, stateless behaviour.
    def input_line(x : Int32, y : Int32, value : String, cx : Int32, preedit : String,
                   fg : Color, bg : Color = Theme.bg, width : Int32? = nil,
                   colors : Array(Color)? = nil, sel : {Int32, Int32}? = nil,
                   prev_start : Int32? = nil) : Int32
      # Some callers move by codepoint. Split the rendered text only at a cluster
      # boundary so neither the block caret nor the IME preedit breaks up a glyph.
      cx = Screen.cluster_start(value, cx.clamp(0, value.size))
      right = {x + (width || (@width - x)), @width}.min
      composing = !preedit.empty?
      # Everything below indexes the visible slice; `colors` and `sel` index the whole value,
      # so they are shifted by `start` where they are read. `value[0..]` is `value` itself.
      start = if prev = prev_start
                Screen.input_window(value, cx, preedit, right - x, prev)
              else
                Screen.input_start(value, cx, preedit, right - x)
              end
      value = value.byte_slice(Screen.input_span(value, start, right - x))
      cx -= start
      prefix = value[0, cx]
      suffix = value[cx..]
      px = x
      px = styled_run(px, y, prefix, start, colors, fg, bg, right) unless prefix.empty?
      # Composition gets its own caret cell before the committed suffix. Measure
      # from the end of the painted preview, including when it was clipped.
      caret_x = px
      if composing
        caret_x = text(px, y, preedit, fg, bg, attr: Attribute::Underline, width: {right - px - 1, 0}.max)
        px = caret_x + 1
      end
      styled_run(px, y, suffix, start + cx, colors, fg, bg, right) unless suffix.empty?
      # Only meaningful with no preedit in flight: composing text shifts every column right
      # of the caret, and a band measured against `value` would sit under the wrong glyphs.
      if sel && !composing
        band_bg, band_fg = Screen.selection_band(bg)
        char_span_bg(x, y, value, (sel[0] - start).clamp(0, value.size),
          (sel[1] - start).clamp(0, value.size), band_bg, width: right - x, fg: band_fg)
      end
      # The terminal's IME UI anchors at the hardware cursor.
      caret_ch = composing ? ' ' : Screen.caret_glyph(value, cx)
      if caret_x < right
        # A wide caret glyph CLAIMS caret_x + 1 as a continuation cell during its own
        # write, so one landing on the field's last column would cross the right edge onto
        # whatever borders it. Draw a space there instead — same guard, and same reason, as
        # the TextArea block caret. Measured, not tested for 2: a zero-width or control char
        # is drawn as its named badge (`⟨ZWSP⟩`, six columns), which crossed the edge the same way.
        caret_ch = ' ' if caret_x + Screen.grapheme_cols(caret_ch.to_s) > right
        cell(caret_x, y, caret_ch, Theme.bg, Theme.accent)
        cursor(caret_x, y)
      end
      start
    end

    # First visible character index of an `input_line` field `width` columns wide: 0 until
    # the caret glyph (or the preedit and its blank caret) would overflow, then far enough
    # right to keep it on screen. Walks by COLUMN width so a CJK value scrolls by columns —
    # specifically `draw_width`, the same grapheme measure as the field's renderer.
    # A zero-width char can have a visible badge in the field. The returned
    # index counts characters, even when several of them form a single glyph.
    # A value already windowed by it fits, so it answers 0 for that slice.
    def self.input_start(value : String, cx : Int32, preedit : String, width : Int32) : Int32
      c = cluster_start(value, cx.clamp(0, value.size))
      # A one-cell reservation can leave a CJK glyph under a blank block even
      # when scrolling by one more column would show the entire character.
      used = if preedit.empty?
               cols = grapheme_cols(caret_glyph(value, c).to_s)
               cols <= width ? cols : 1
             else
               draw_width(preedit) + 1
             end
      return c if used >= width
      # When byte and character offsets coincide we can inspect just the
      # suffix that fills the field. Earlier clusters each cost at least
      # one cell, so none can change the answer. Still check the bytes:
      # controls and invalid UTF-8 can also have one byte per character.
      if value.size == value.bytesize
        count = {c, width - used}.min
        return c - count if printable_ascii?(value.to_slice[c - count, count])
      end
      # Short fields often fit outright. Avoid allocating a queue for them.
      budget = width - used
      return 0 if c <= budget && draw_width(value[0, c]) <= budget
      fit_input_prefix(value, c, budget)
    end

    private def self.fit_input_prefix(value : String, c : Int32, budget : Int32) : Int32
      # Each cluster costs at least one cell. Restart far enough back to
      # fill the field, then retain only the last budget clusters even if
      # an ambiguous run (e.g. flags) required a much earlier restart.
      stop = byte_offset(value, c)
      offset, _ = cluster_anchor(value, stop, budget)
      window = Deque({Int32, Int32}).new
      each_cluster_end(value, offset) do |ending, chars|
        window.shift if window.size == budget
        window << {offset, chars}
        offset = ending
        break if ending >= stop
      end
      while cluster = window.pop?
        offset, chars = cluster
        glyph = chars == 1 ? Char::Reader.new(value, offset).current_char : display_cluster(value, offset, stop, chars)
        budget -= {visible_grapheme_width(glyph), 1}.max
        break if budget < 0
        c -= chars
        stop = offset
      end
      c
    end

    # `input_start` with memory. `prev` is the start the field's last frame drew from, and the
    # window keeps it while the caret is still inside: it moves only when the caret leaves,
    # past the right edge by just enough (`input_start`), past the left edge onto the caret.
    # It never hides more on the left than filling the field to the value's end needs, so a
    # deletion at the end pulls the text back in rather than leaving blank columns behind it.
    #
    # Stateless `input_start` re-derived the window from the caret every frame, so a press in
    # a scrolled field moved the caret, the next frame snapped the window to the caret's new
    # minimum, and every drag event after it was rebased on text that had just jumped: the
    # caret ran left while the pointer moved right, and the band took text it never touched.
    def self.input_window(value : String, cx : Int32, preedit : String, width : Int32, prev : Int32) : Int32
      c = cx.clamp(0, value.size)
      prev = cluster_start(value, prev.clamp(0, value.size))
      return cluster_start(value, c) if c < prev
      fresh = input_start(value, c, preedit, width)
      return fresh if fresh >= prev # the end-of-field clamp cannot push us further left
      # If even a full window plus lookahead leaves text, the end clamp
      # cannot pull us left. Avoid walking the rest of a mixed line on
      # every drag. For single-byte text the end check is already cheap.
      if value.bytesize != value.size && value.size - prev > width
        return prev if input_span(value, prev, width).end < value.bytesize
      end
      fill = input_start(value, value.size, preedit, width)
      {prev, {fill, fresh}.max}.min
    end

    # The selection band over a field drawn on `bg`, as {band, ink}. The accent band is what
    # every pane selects with, and also what `Frame.row_band` fills a SELECTED form row with:
    # a field on that row painted its selection in its own background, so the band only
    # dimmed the text it covered and the next key replaced a selection nobody could see. On
    # that row the band steps one more notch (`border_focus`, the hairline a focused card is
    # drawn in, which every palette sets apart from `accent_bg`) and its text takes whichever
    # pole of the palette stands farther from it, so it reads on dark and light themes alike.
    def self.selection_band(bg : Color) : {Color, Color}
      return {Theme.accent_bg, Theme.text} unless bg == Theme.accent_bg
      band = Theme.border_focus
      l = Theme.luma(band)
      ink = Theme.luma(Theme.paper) - l > l - Theme.luma(Theme.soot) ? Theme.paper : Theme.soot
      {band, ink}
    end

    # A cluster costs at least one column. Keep one more than can fit so
    # clipping and pointer hits can distinguish the last cell from an ellipsis.
    protected def self.input_span(value : String, start : Int32, columns : Int32) : Range(Int32, Int32)
      count = {columns, 0}.max
      offset = byte_offset(value, start)
      return offset...value.bytesize if count >= value.size - start - 1
      if printable_ascii?(value.to_slice[offset, count + 1])
        return offset...(offset + count + 1)
      end

      each_cluster_end(value, offset) do |ending, _|
        return offset...ending if count == 0
        count -= 1
      end
      offset...value.bytesize
    end

    # The character index a click `dx` columns into an `input_line` field lands on, given the
    # `start` that field's last frame drew from (`input_line`'s return; 0 for a field drawn
    # unwindowed). The one place a click is rebased by the scroll offset.
    def self.input_click(value : String, start : Int32, dx : Int32) : Int32
      input_hit(value, start, dx, nil, nil).caret
    end

    def self.input_pointer(value : String, start : Int32, dx : Int32, width : Int32,
                           painted : Range(Int32, Int32)? = nil) : PointerHit
      input_hit(value, start, dx, width, painted)
    end

    private def self.input_hit(value : String, start : Int32, dx : Int32, width : Int32?,
                               painted : Range(Int32, Int32)?) : PointerHit
      start = start.clamp(0, value.size)
      return pointer_hit(value, dx, width: width, painted: painted) if start == 0
      return PointerHit.new(start, nil) if dx < 0
      window = painted.try { |span| (span.begin - start)..(span.end - start) }
      # Inspect through the pointed cell without copying the scrolled suffix.
      size = value.size - start
      cells = dx < size ? dx + 1 : size
      hit = if value.bytesize == value.size && printable_ascii?(value.to_slice[start, cells])
              ascii_hit(size, dx, 0, width, window)
            else
              span = input_span(value, start, cells)
              pointer_hit(value.byte_slice(span), dx, width: width, painted: window)
            end
      PointerHit.new(start + hit.caret, hit.character.try { |i| start + i })
    end

    # Per-character-coloured text with no caret — the static counterpart to input_line,
    # for readouts like a committed filter query. Returns the x after the last cell.
    def styled_text(x : Int32, y : Int32, str : String, colors : Array(Color)?,
                    fg : Color, bg : Color = Theme.bg, width : Int32? = nil) : Int32
      styled_run(x, y, str, 0, colors, fg, bg, x + (width || (@width - x)))
    end

    # Clip the whole slice before styling. Syntax colours index source characters,
    # but the first character's colour applies to its entire grapheme.
    private def styled_run(x : Int32, y : Int32, str : String, offset : Int32,
                           colors : Array(Color)?, fg : Color, bg : Color, right : Int32) : Int32
      right = {right, @width}.min
      room = {right - x, 0}.max
      return text(x, y, str, fg, bg, width: room) unless colors
      return x if room == 0
      if Screen.printable_prefix?(str, room)
        return draw_ascii(x, y, str, room, bg, Attribute::None) { |i| colors[offset + i]? || fg }
      end
      draw_unicode(x, y, str, room, bg, Attribute::None) { |i| colors[offset + i]? || fg }
    end
  end
end
