require "weak_ref"
require "../utf8"

module Gori::Tui
  # The byte offset of a character index in a LONG non-ASCII string, without walking to it.
  #
  # `String#[]` and `char_index_to_byte_index` count from byte zero, and a drawn frame asks once
  # per row: 44 rows near the end of a one-line 2 MB Korean JSON body walked it 44 times, every
  # frame, on the thread the proxy runs on. Here the string is walked once, keeping the offset
  # of every `STEP`th character, and each question walks less than one step from there.
  #
  # The last few strings asked about are remembered by identity, and weakly: a closed detail's
  # body is not held for this.
  module CharSeek
    # Below this a walk is cheaper than looking the string up.
    MIN_BYTES = 16 * 1024
    STEP      = 1024
    # A split pane asks about both bodies, each as its drawn spans and as the caret's plain line.
    SLOTS = 8

    private record Table, string : WeakRef(String), marks : Array(Int32)

    @@tables = [] of Table

    def self.byte_offset(string : String, index : Int32) : Int32
      raise IndexError.new unless 0 <= index <= string.size
      at = marks(string)[index // STEP]
      (index % STEP).times { at += width(string, at) }
      at
    end

    private def self.marks(string : String) : Array(Int32)
      if table = @@tables.find(&.string.value.same?(string))
        return table.marks
      end
      marks = Array(Int32).new(string.size // STEP + 1)
      at = 0
      (0..string.size).step(STEP) do |i|
        marks << at
        {STEP, string.size - i}.min.times { at += width(string, at) }
      end
      @@tables.shift if @@tables.size >= SLOTS
      @@tables << Table.new(WeakRef.new(string), marks)
      marks
    end

    # Counted as `String#size` counts: each byte of an invalid sequence is its own character.
    private def self.width(string : String, at : Int32) : Int32
      {Utf8.width_at(string.to_unsafe, at, string.bytesize), 1}.max
    end
  end
end
