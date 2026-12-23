require "../ascii_bytes"

module Gori
  module Dom
    # In-place edits to a message head. Only for a head whose field lines are plain
    # (`Codec::Http1.obfuscated_header?` is false): a folded value is not one line.
    module Head
      # `head` with every field passed to the block as {lower-case name, value}: the string it
      # returns replaces the value, and nil drops the whole line. A value returned unchanged
      # leaves its bytes alone.
      def self.edit(head : Bytes, & : String, String -> String?) : Bytes
        io = IO::Memory.new(head.size + 256)
        pos = 0
        AsciiBytes.each_head_field(head) do |name_at, name_end, value_at, value_end|
          next if name_at == 0 # the start line
          value = String.new(head[value_at, value_end - value_at])
          edited = yield String.new(head[name_at, name_end - name_at]).downcase, value
          next if edited == value
          io.write(head[pos, (edited ? value_at : name_at) - pos])
          io << edited if edited
          pos = edited ? value_end : (head.index(0x0a_u8, value_end) || head.size - 1) + 1
        end
        return head if pos == 0
        io.write(head[pos..])
        io.to_slice
      end

      # `head` with one more field before the blank line that ends it.
      def self.add(head : Bytes, line : String) : Bytes
        io = IO::Memory.new(head.size + line.bytesize + 2)
        io.write(head[0, head.size - 2])
        io << line << "\r\n\r\n"
        io.to_slice
      end
    end
  end
end
