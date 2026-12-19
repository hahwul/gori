module Gori::Tui
  # OUTPUT keeps the original text for Copy. Unlike Highlight::BodyLines, a CR
  # before a newline belongs to the line and occupies a selectable cell.
  class DecoderOutput
    @text : String
    getter size = 1
    @starts = [0] of Int32

    # A newline-only 32 MiB result needs 4 MiB of checkpoints. Walking at
    # most 31 separators from one is independent of the scroll position.
    STRIDE = 32

    def initialize(@text : String)
      bytes = @text.to_slice
      pos = 0
      while nl = bytes.index(10_u8, pos)
        pos = nl + 1
        @starts << pos if @size.divisible_by?(STRIDE)
        @size += 1
      end
    end

    # Searches and multi-line copies already visit lines in order.
    @next_line = 0
    @next_pos = 0

    def raw(i : Int32) : String
      return "" unless 0 <= i < @size
      return @text if @size == 1
      bytes = @text.to_slice
      pos = @next_pos
      if i != @next_line
        pos = @starts[i // STRIDE]
        (i % STRIDE).times { pos = bytes.index!(10_u8, pos) + 1 }
      end
      finish = bytes.index(10_u8, pos) || bytes.size
      @next_line = i + 1
      @next_pos = finish + 1
      return "" if finish == pos
      @text.byte_slice(pos, finish - pos)
    end

    # One placeholder per control character keeps selection offsets aligned
    # with raw text. LF is structural except in single-row previews.
    def self.sanitize(text : String, *, row : Bool = false) : String
      # Avoid decoding a large single-line ASCII document character by
      # character. Non-ASCII still needs the full Unicode control test.
      return text if text.to_slice.all? { |b| 32 <= b < 127 }
      return text unless text.each_char.any? { |c| (row || c != '\n') && c.control? }
      text.gsub { |c| (row || c != '\n') && c.control? ? '·' : c }
    end

    # ReadPane asks for a visible line many times per frame. A search
    # traverses the whole document and must not permanently cache it.
    CACHE_LINES = 128
    @visible = {} of Int32 => String

    def line(i : Int32) : String
      if hit = @visible[i]?
        return hit
      end
      @visible.clear if @visible.size >= CACHE_LINES
      @visible[i] = DecoderOutput.sanitize(raw(i), row: true)
    end
  end
end
