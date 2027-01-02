require "../ascii_bytes"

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
      while pos < bytes.size
        # Skip empty lines without a separate memchr for each one.
        unless bytes[pos] == 10
          pos = bytes.index(10_u8, pos) || break
        end
        pos += 1
        @starts << pos if @size.divisible_by?(STRIDE)
        @size += 1
      end
      @visible = Array.new({@size, CACHE_LINES}.min, {-1, ""})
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
      bytes = text.to_slice
      return text if AsciiBytes.printable?(bytes)
      return sanitize_ascii(text, row) if AsciiBytes.ascii_only?(bytes)
      return text unless text.each_char.any? { |c| (row || c != '\n') && c.control? }
      text.gsub { |c| (row || c != '\n') && c.control? ? '·' : c }
    end

    # Each ASCII control replaced by a middle dot adds exactly one byte.
    # Size the string once instead of growing and then shrinking a large buffer.
    private def self.sanitize_ascii(text : String, row : Bool) : String
      extra = text.to_slice.count { |b| replace?(b, row) }
      return text if extra == 0
      String.build(text.bytesize + extra) do |io|
        text.each_byte do |b|
          if replace?(b, row)
            io << '·'
          else
            io.write_byte(b)
          end
        end
      end
    end

    private def self.replace?(byte : UInt8, row : Bool) : Bool
      (row || byte != 10) && byte.chr.ascii_control?
    end

    # Consecutive rows occupy distinct slots. Scrolling one row into a
    # full cache evicts just one line, keeping the rest of the viewport.
    CACHE_LINES = 128
    @visible : Array({Int32, String})

    def line(i : Int32) : String
      return "" unless 0 <= i < @size
      slot = i % CACHE_LINES
      index, cached = @visible[slot]
      return cached if index == i
      text = DecoderOutput.sanitize(raw(i), row: true)
      @visible[slot] = {i, text}
      text
    end
  end
end
