require "./screen"
require "./theme"
require "./hex_view"
require "./viewport"
require "./line_edit"

module Gori::Tui
  # Editable byte buffer rendered as a hex dump (the writable counterpart of the
  # read-only HexView). Holds the bytes as a mutable Array(UInt8) and a nibble
  # cursor; supports overtype (hex digits), insert/delete bytes, and navigation.
  # Byte-faithful — bytes never round-trip through a String here (only at the
  # RepeaterView boundary on enter/exit/persist, which is documented as lossy).
  class HexEdit
    HEXD = "0123456789abcdef"

    # Bytes per row, as the last frame drew them (`HexView.cols`): the cursor moves by it.
    @cols : Int32 = HexView::COLS

    getter bytes : Array(UInt8)
    getter nib : Int32     # nibble cursor: 0..len*2 (len*2 = the append slot)
    getter? mutated : Bool # true once any edit changed the bytes (a pure peek stays false)
    # How many edits have landed — the monotonic counter `TextArea#edits` provides, and for the
    # same job: a cache keyed on the buffer's identity (the Intercept detail preview) needs to
    # know that the SAME buffer changed. `mutated?` cannot answer that; it latches once.
    getter edits : Int32

    def initialize(src : Bytes)
      @bytes = src.to_a
      @nib = 0
      @mutated = false
      @edits = 0
    end

    # One edit: `old` at byte `at` became `new`, and the cursor went from `nib` to `nib_after`.
    private record Step, at : Int32, old : Array(UInt8), new : Array(UInt8), nib : Int32, nib_after : Int32 do
      def retained_bytes : Int64
        (old.size + new.size + 64).to_i64
      end

      def inverse : Step
        Step.new(at, new, old, nib_after, nib)
      end
    end

    @undo = [] of Step
    @redo = [] of Step
    @half_typed = false # the newest step typed a high nibble, and the cursor has not moved since

    def len : Int32
      @bytes.size
    end

    # This view stays local to the comparison or copy. A later edit can
    # move the array, and exported snapshots must own their storage.
    private def byte_view : Bytes
      Bytes.new(@bytes.to_unsafe, @bytes.size, read_only: true)
    end

    def to_bytes : Bytes
      byte_view.dup
    end

    def holds?(raw : Bytes) : Bool
      byte_view == raw
    end

    def at_top? : Bool
      @nib < @cols * 2 # cursor is in the first row
    end

    # --- navigation (all clamp to 0..len*2) ---
    def move_left : Nil
      @half_typed = false
      @nib = (@nib - 1).clamp(0, len * 2)
    end

    def move_right : Nil
      @half_typed = false
      @nib = (@nib + 1).clamp(0, len * 2)
    end

    def move_rows(dr : Int32) : Nil
      @half_typed = false
      @nib = (@nib + dr * @cols * 2).clamp(0, len * 2)
    end

    # Rows when `dr` is non-zero, else one nibble left/right by `dc`'s sign.
    def move(dr : Int32, dc : Int32) : Nil
      if dr != 0
        move_rows(dr)
      elsif dc < 0
        move_left
      elsif dc > 0
        move_right
      end
    end

    def home : Nil
      @half_typed = false
      @nib = (@nib // 2 // @cols) * @cols * 2 # start of the current row
    end

    def end_of_row : Nil
      @half_typed = false
      row = @nib // 2 // @cols
      @nib = {(row * @cols + @cols) * 2 - 1, len * 2}.min
    end

    # Mouse: move the nibble cursor to a click, inverting draw_row's layout. `rect`
    # and `scroll` are what render() received. A click on a hex digit lands on that
    # nibble; on an ASCII char, that byte's high nibble; on a gap/offset, a no-op.
    # Coords are 0-based.
    def click_to_nibble(rect : Rect, mx : Int32, my : Int32, scroll : Int32) : Nil
      return if rect.empty? || my < rect.y
      @half_typed = false
      row = scroll + (my - rect.y)
      return if row < 0
      base = row * @cols # first byte index on the clicked row
      if no = hex_nibble_col(rect.x, mx)
        @nib = (base * 2 + no).clamp(0, len * 2)
      elsif col = ascii_col(rect.x, mx)
        @nib = ((base + col) * 2).clamp(0, len * 2)
      end
    end

    # The within-row nibble offset (col*2 + low?) for a hex-cell click at column `mx`,
    # else nil. Mirrors draw_row's hx advance: high nibble at x+10+col*3 (+1 after the
    # byte-7 mid-row gap), low nibble one cell right.
    private def hex_nibble_col(x : Int32, mx : Int32) : Int32?
      @cols.times do |col|
        hi = x + 10 + col * 3 + (col >= 8 ? 1 : 0)
        return col * 2 if mx == hi
        return col * 2 + 1 if mx == hi + 1
      end
      nil
    end

    # The byte column for an ASCII-gutter click, else nil. The ASCII chars start two
    # columns past the hex block (the closing space + the '|' bar): x + 10 + @cols*3 + 1 + 2.
    private def ascii_col(x : Int32, mx : Int32) : Int32?
      col = mx - (x + 10 + @cols * 3 + 1 + 2)
      (0 <= col < @cols) ? col : nil
    end

    # --- edits (return true iff they mutated, so the caller marks dirty) ---

    # Overtype the nibble under the cursor with `v` (0..15) and advance one nibble.
    # At the append slot (or on an empty buffer) it grows the buffer by one byte.
    def set_nibble(v : Int32) : Bool
      b = @nib // 2
      high = @nib.even?
      cur = @bytes[b]? || 0_u8
      byte = high ? (cur & 0x0f_u8) | (v.to_u8 << 4) : (cur & 0xf0_u8) | v.to_u8
      half = !high && @half_typed ? @undo.pop? : nil # the byte's other half joins its step
      change(b, @bytes[b]? ? 1 : 0, [byte], @nib + 1)
      @undo[-1] = @undo.last.copy_with(old: half.old, nib: half.nib) if half
      @half_typed = high
      true
    end

    # Insert a 0x00 byte at the cursor byte; cursor lands on its high nibble.
    def insert_byte : Bool
      b = @nib // 2
      change(b, 0, [0_u8], b * 2)
    end

    # Delete the byte BEFORE the cursor (like text backspace).
    def backspace : Bool
      b = @nib // 2
      return false if b == 0
      change(b - 1, 1, [] of UInt8, @nib - 2)
    end

    # Delete the byte UNDER the cursor.
    def delete : Bool
      b = @nib // 2
      return false if b >= @bytes.size
      change(b, 1, [] of UInt8, @nib)
    end

    # Take back the last edit, or put it back. False when there is none.
    def undo : Bool
      travel(@undo, @redo)
    end

    def redo : Bool
      travel(@redo, @undo)
    end

    private def travel(from : Array(Step), to : Array(Step)) : Bool
      return false unless step = from.pop?
      to << step.inverse
      put(step.at, step.new.size, step.old, step.nib)
    end

    # Replace `count` bytes at `at` with `bytes`, as one undo step.
    private def change(at : Int32, count : Int32, bytes : Array(UInt8), nib : Int32) : Bool
      old, before = @bytes[at, count], @nib
      put(at, count, bytes, nib)
      @undo << Step.new(at, old, bytes, before, @nib)
      UndoHistory.trim(@undo)
      @redo.clear
      true
    end

    private def put(at : Int32, count : Int32, bytes : Array(UInt8), nib : Int32) : Bool
      @half_typed = false
      @bytes[at, count] = bytes
      @nib = nib.clamp(0, len * 2)
      mutate!
    end

    # The key ladder every pane hosting a hex editor walks (the Repeater's `^X`, the Intercept
    # binary hold): arrows, Home/End, Ins/Del/⌫, and an unmodified hex digit overtyping the
    # nibble under the cursor. Returns true iff the bytes changed, so the caller marks itself
    # dirty; navigation never does.
    def handle_key(ev : Termisu::Event::Key) : Bool
      key = ev.key
      return false if nav_key(key)
      case LineEdit.history_action(ev)
      when :undo then return undo
      when :redo then return redo
      end
      case
      when key.insert?    then insert_byte
      when key.delete?    then delete
      when key.backspace? then backspace
      else
        c = ev.char || key.to_char
        v = c.try(&.to_i?(16)) unless ev.ctrl? || ev.alt?
        v ? set_nibble(v) : false # only 0-9a-fA-F take effect
      end
    end

    # Arrows and Home/End; true when `key` was one of them.
    private def nav_key(key : Termisu::Input::Key) : Bool
      case
      when key.up?    then move(-1, 0)
      when key.down?  then move(1, 0)
      when key.left?  then move(0, -1)
      when key.right? then move(0, 1)
      when key.home?  then home
      when key.end?   then end_of_row
      else                 return false
      end
      true
    end

    # Every mutator's tail: latch `mutated?` and advance `edits`, returning true so the caller
    # can mark itself dirty in one expression. One place, so a new edit cannot bump one and
    # forget the other.
    private def mutate! : Bool
      @edits += 1
      @mutated = true
    end

    # Draw rows [scroll, scroll + rect.h) with the cursor highlighted; returns the
    # (possibly adjusted) scroll so the caller persists scroll-to-cursor.
    def render(screen : Screen, rect : Rect, focused : Bool, scroll : Int32) : Int32
      return scroll if rect.w < 1 || rect.h < 1
      @cols = HexView.cols(rect.w)
      cur_row = @nib // 2 // @cols
      total = {HexView.rows(len, @cols), cur_row + 1}.max
      # `scroll` is a PARAMETER the caller persists (`@scroll_req = h.render(…, @scroll_req)`),
      # so this is the shared derivation at its plainest — no ivar on either side, the pure
      # signature the module was written for. `total` is what the loop below breaks against.
      scroll = Viewport.scroll_to_show(cur_row, scroll, rect.h, total)
      right = rect.x + rect.w # clip every column to the pane (cells otherwise bleed into the next pane)
      (0...rect.h).each do |i|
        row = scroll + i
        break if row >= total
        draw_row(screen, rect.x, rect.y + i, row, right, focused)
      end
      scroll
    end

    private def draw_row(screen : Screen, x : Int32, y : Int32, row : Int32, right : Int32, focused : Bool) : Nil
      off = row * @cols
      cur_b = @nib // 2
      cur_hi = @nib.even?
      screen.text(x, y, "%08x" % off, Theme.muted, width: {right - x, 0}.max)
      hx = x + 10
      cursor_x = nil.as(Int32?)
      (0...@cols).each do |col|
        idx = off + col
        cur = focused && idx == cur_b
        if hx + 1 < right # don't draw past the pane edge
          if idx < @bytes.size
            b = @bytes[idx]
            draw_nibble(screen, hx, y, HEXD[b >> 4], cur && cur_hi)
            draw_nibble(screen, hx + 1, y, HEXD[b & 0x0f_u8], cur && !cur_hi)
          elsif cur && idx == @bytes.size
            screen.cell(hx, y, '_', Theme.bg, Theme.accent) # append slot caret
            screen.cell(hx + 1, y, '_', Theme.muted, Theme.bg)
          end
          cursor_x = (cur_hi ? hx : hx + 1) if cur
        end
        hx += 3
        hx += 1 if col == 7
      end
      # ASCII gutter: |....|, cursor byte inverted; clipped to the pane edge.
      ax = hx + 1
      n = {len - off, 0}.max.clamp(0, @cols) # bytes shown on this row (0 on an empty/append row)
      screen.cell(ax, y, '|', Theme.muted) if ax < right
      (0...n).each do |col|
        cx = ax + 1 + col
        break if cx >= right
        b = @bytes[off + col]
        ch = (b >= 0x20_u8 && b <= 0x7e_u8) ? b.unsafe_chr : '.'
        cur = focused && (off + col) == cur_b
        screen.cell(cx, y, ch, cur ? Theme.bg : Theme.muted, cur ? Theme.accent : Theme.bg)
      end
      cbar = ax + 1 + n
      screen.cell(cbar, y, '|', Theme.muted) if cbar < right # closing bar always (even on empty/append rows)
      screen.cursor(cursor_x, y) if cursor_x && focused
    end

    private def draw_nibble(screen : Screen, x : Int32, y : Int32, ch : Char, cursor : Bool) : Nil
      screen.cell(x, y, ch, cursor ? Theme.bg : Theme.text, cursor ? Theme.accent : Theme.bg)
    end
  end
end
