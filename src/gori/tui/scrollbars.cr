require "./geometry"

module Gori::Tui
  # The rail replaces the right border. Only the extra hit column is inside
  # the pane, so even on a shared divider it never reaches into its neighbour.
  class Scrollbars
    record Position, top : Int32, row : Int32, interior_drag : Bool = false do
      # Some lists derive their viewport from a fixed cursor position (e.g.
      # the last visible row). Invert that layout while dragging, preserving
      # the exact first and last items at the ends and proportional clicks.
      def anchored_row(offset : Int32) : Int32
        interior_drag ? top + offset : row
      end
    end

    struct Track
      getter body : Rect
      getter total : Int32
      getter top : Int32
      getter length : Int32
      getter offset : Int32

      def self.for(body : Rect, total : Int32, top : Int32 = 0) : self?
        new(body, total, top) if body.w > 0 && body.h >= 2 && total > body.h
      end

      private def initialize(@body : Rect, @total : Int32, top : Int32)
        h = body.h
        @top = top.clamp(0, total - h)
        # Leave room to travel even in a two-row pane.
        @length = (h.to_i64 * h // total).to_i.clamp(h >= 4 ? 2 : 1, h - 1)
        @offset = scale(@top, total - h, h - @length)
      end

      def hit?(x : Int32, y : Int32) : Bool
        body.right - 1 <= x <= body.right && body.y <= y < body.bottom
      end

      def thumb?(y : Int32) : Bool
        body.y + offset <= y < body.y + offset + length
      end

      # Lists select the proportional row. Free-scrolling panes centre the thumb.
      def click(y : Int32) : Position
        i = y - body.y
        span = body.h - length
        Position.new(scale((i - length // 2).clamp(0, span), span, total - body.h),
          (i.to_i64 * (total - 1) // (body.h - 1)).to_i)
      end

      # Keep the grabbed cell under the pointer. Use the original viewport at
      # zero displacement, even if many offsets round to the same terminal row.
      def drag(y : Int32, press_y : Int32, original : Track) : Position
        # Live lists can change the thumb length mid-gesture. Retain the
        # grabbed cell if it still exists, using the new travel distance.
        cell = {press_y - body.y - original.offset, length - 1}.min
        span = body.h - length
        at = (y - body.y - cell).clamp(0, span)
        last = total - body.h
        first = y == press_y && total == original.total ? original.top : scale(at, span, last)
        Position.new(first, scale(first, last, total - 1), 0 < first < last)
      end

      private def scale(value : Int32, from : Int32, to : Int32) : Int32
        ((value.to_i64 * to + from // 2) // from).to_i
      end
    end

    private record Target, track : Track, native_click : Bool, seek : Proc(Position, Nil)
    private record Grab, track : Track, y : Int32
    @targets = [] of Target
    @grab : Grab?
    @last_y : Int32?

    def clear : Nil
      @targets.clear
    end

    def cancel : Nil
      @grab = nil
    end

    def add(track : Track, native_click : Bool, seek : Proc(Position, Nil)) : Nil
      @targets << Target.new(track, native_click, seek)
    end

    def grabbed?(body : Rect) : Bool
      @grab.try(&.track.body) == body
    end

    # The project picker and wizard have separate event loops and no
    # controller click handlers for their scrollbars.
    def handle_mouse(ev : Termisu::Event::Mouse) : Bool
      return drag(ev.y - 1) if ev.motion?
      cancel
      ev.button.left? && ev.press? && press(ev.x - 1, ev.y - 1) { }
    end

    # Only an actual track click may use the controller's existing click
    # logic (focus, filters, etc.). Motion never synthesizes another click.
    def press(x : Int32, y : Int32, & : Int32 ->) : Bool
      cancel
      target = @targets.reverse_each.find(&.track.hit?(x, y))
      return false unless target
      track = target.track
      if track.thumb?(y)
        @grab = Grab.new(track, y)
        @last_y = y
      elsif target.native_click
        yield track.body.right
      else
        target.seek.call(track.click(y))
      end
      true
    end

    def drag(y : Int32) : Bool
      grab = @grab || return false
      return true if y == @last_y
      @last_y = y
      # Redraws replace the callbacks. Never retain a stale view or switch
      # to the panel under the pointer when a drag leaves its original rail.
      if target = @targets.reverse_each.find { |t| t.track.body == grab.track.body }
        target.seek.call(target.track.drag(y, grab.y, grab.track))
      else
        cancel
      end
      true
    end
  end
end
