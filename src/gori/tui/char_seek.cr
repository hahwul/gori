require "weak_ref"
require "../utf8"
require "../ascii_bytes"

module Gori::Tui
  # The byte offset of a character index in a LONG non-ASCII string, without walking to it.
  #
  # `String#[]` and `char_index_to_byte_index` count from byte zero, and a drawn frame asks once
  # per row: 44 rows near the end of a one-line 2 MB Korean JSON body walked it 44 times, every
  # frame, on the thread the proxy runs on. Walk only as far as needed, keeping the offset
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

    private class Table
      getter string : WeakRef(String)
      getter marks : Array(Int32)
      property index = 0
      property offset = 0

      def initialize(@string : WeakRef(String), @marks : Array(Int32))
      end
    end

    @@tables = [] of Table

    def self.byte_offset(string : String, index : Int32) : Int32
      raise IndexError.new unless 0 <= index <= string.size
      slot = index // STEP
      table = table_for(string, slot)
      # Successive screen rows often begin in the same checkpoint.
      if slot * STEP <= table.index <= index
        at = table.offset
        count = index - table.index
      else
        at = checkpoint(string, table.marks, slot)
        count = index % STEP
      end
      at = advance(string, at, count)
      table.index = index
      table.offset = at
    end

    private def self.table_for(string : String, slot : Int32) : Table
      if table = @@tables.find(&.string.value.same?(string))
        return table
      end
      table = Table.new(WeakRef.new(string), Array(Int32).new(slot + 1) << 0)
      @@tables.shift if @@tables.size >= SLOTS
      @@tables << table
      table
    end

    private def self.checkpoint(string : String, marks : Array(Int32), slot : Int32) : Int32
      return marks[slot] if slot < marks.size
      # Advance only by complete steps, resuming at the last known offset.
      # byte_offset has checked that this checkpoint is inside the string.
      at = marks.last
      while marks.size <= slot
        at = advance(string, at, STEP)
        marks << at
      end
      at
    end

    # Each remaining character occupies at least one byte. Check only
    # that many bytes so a short step never reads beyond the string.
    private def self.advance(string : String, at : Int32, count : Int32) : Int32
      if count >= 16 && AsciiBytes.ascii_only?(string.to_slice[at, count])
        return at + count
      end
      count.times { at += width(string, at) }
      at
    end

    # Counted as `String#size` counts: each byte of an invalid sequence is its own character.
    private def self.width(string : String, at : Int32) : Int32
      {Utf8.width_at(string.to_unsafe, at, string.bytesize), 1}.max
    end
  end
end
